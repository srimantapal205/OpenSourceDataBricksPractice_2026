"""Grid Bricks — EDSUS Grid Operations variant.

Serves grid-operations telemetry for the EDSUS network from Unity Catalog
(`edsus.gridops.*`) and AI status predictions from the `edsus_ai_model`
serving endpoint.

Authorization is user-delegated: the Databricks Apps runtime forwards the
signed-in user's access token in the `x-forwarded-access-token` request
header, and every backend call (SQL Statement Execution, Model Serving)
runs with that user's permissions. No service principal or PAT is stored
anywhere — viewers only ever see data they are allowed to see.

API:
  GET /                            compiled React frontend
  GET /api/grid/overview           summary KPIs + all sites (site_overview)
  GET /api/grid/sites?q=...        site search suggestions
  GET /api/grid/lookup?q=...       resolve free text to a full site detail payload
  GET /api/grid/site/<site_id>     one site: current metrics, incidents, maintenance
  GET /api/grid/incidents          recent incidents across the grid
  GET /api/grid/predict/<site_id>  AI status prediction from the latest telemetry
"""
import os
from typing import Any, Optional

import requests
from flask import Flask, jsonify, request
from werkzeug.exceptions import HTTPException

APP_NAME = os.environ.get("DATABRICKS_APP_NAME", "grid-app")
WAREHOUSE_ID = os.environ.get("GRID_SQL_WAREHOUSE_ID", "9ddd8e60ba810fdd")
SERVING_ENDPOINT = os.environ.get("GRID_SERVING_ENDPOINT", "edsus_ai_model")
DEFAULT_HOST = "https://dbc-4059e6ec-5de5.cloud.databricks.com"

SQL_WAIT_TIMEOUT = "30s"     # SQL Statement Execution inline wait
SQL_HTTP_TIMEOUT = 45        # seconds for the statements HTTP call itself
SERVING_HTTP_TIMEOUT = 180   # scale-to-zero cold start can take a couple of minutes

session = requests.Session()

# The module lives in backend/, so point static_folder at the app root's
# static/ directory; static_url_path stays /static.
app = Flask(__name__, static_folder="../static")


# ---------------------------------------------------------------------------
# Databricks access helpers (user-delegated)
# ---------------------------------------------------------------------------
def workspace_host() -> str:
    """Workspace host; the Apps runtime injects DATABRICKS_HOST."""
    return os.environ.get("DATABRICKS_HOST", DEFAULT_HOST).rstrip("/")


def user_token() -> str:
    """Signed-in user's forwarded token; raises when the app is viewed anonymously."""
    token = request.headers.get("x-forwarded-access-token")
    if not token:
        raise PermissionError("Sign in is required to view grid operations data.")
    return token


def api_headers() -> dict[str, str]:
    return {"Authorization": f"Bearer {user_token()}"}


# ---------------------------------------------------------------------------
# SQL helpers
# ---------------------------------------------------------------------------
def run_sql(statement: str, parameters: Optional[list[dict[str, Any]]] = None) -> list[dict[str, Any]]:
    """Run one SQL statement on the configured warehouse with the user's token.

    Uses the SQL Statement Execution API with an inline wait, so small
    grid queries return their rows in the same response.
    """
    payload: dict[str, Any] = {
        "statement": statement,
        "warehouse_id": WAREHOUSE_ID,
        "wait_timeout": SQL_WAIT_TIMEOUT,
    }
    if parameters:
        payload["parameters"] = parameters

    try:
        response = session.post(
            f"{workspace_host()}/api/2.0/sql/statements",
            headers=api_headers(),
            json=payload,
            timeout=SQL_HTTP_TIMEOUT,
        )
    except requests.RequestException as exc:
        raise RuntimeError("Grid data service is unreachable. Please try again.") from exc

    if response.status_code in (401, 403):
        raise PermissionError(
            "You do not have access to the grid operations data or its SQL warehouse."
        )
    if response.status_code == 429:
        raise RuntimeError("Grid data service is busy. Please try again shortly.")
    if response.status_code != 200:
        raise RuntimeError(f"Grid query failed (HTTP {response.status_code}).")

    body = response.json()
    state = (body.get("status") or {}).get("state")
    if state != "SUCCEEDED":
        raise RuntimeError(f"Grid query did not complete (state {state or 'UNKNOWN'}).")

    result = body.get("result") or {}
    columns = [c.get("name") for c in result.get("columns") or []]
    rows = result.get("data_array") or []
    return [dict(zip(columns, row)) for row in rows]


def text_param(name: str, value: str) -> dict[str, str]:
    return {"name": name, "value": value, "type": "STRING"}


def iso(value: Any) -> Optional[str]:
    """Normalize SQL timestamp strings (e.g. '2026-12-26 17:36:50.9') to ISO-8601 UTC."""
    if not value:
        return None
    text = str(value).replace(" ", "T")
    if text.endswith(("Z", "z")) or "+" in text or (len(text) > 10 and text[-6] == "-"):
        return text
    return text + "Z"


def num(value: Any) -> Optional[float]:
    if value is None or value == "":
        return None
    return float(value)


def as_int(value: Any) -> int:
    return int(value or 0)


# ---------------------------------------------------------------------------
# Site detail assembly
# ---------------------------------------------------------------------------
SITE_OVERVIEW_COLUMNS = """
    site_id, site_name, region, site_type, city, state_province,
    CAST(capacity_mw AS DOUBLE) AS capacity_mw, criticality,
    load_mw, load_pct, voltage_kv, temperature_c,
    health_score, status, active_incidents, measured_at
"""


def site_detail(site_id: str) -> dict[str, Any]:
    """One site's current overview, metric history, incidents and maintenance."""
    site_rows = run_sql(
        f"""
        SELECT {SITE_OVERVIEW_COLUMNS}
        FROM edsus.gridops.site_overview
        WHERE site_id = :site
        """,
        [text_param("site", site_id)],
    )
    if not site_rows:
        raise LookupError(f"No grid site found with id '{site_id}'.")

    site = site_rows[0]
    site["measured_at"] = iso(site.get("measured_at"))

    # Metric history: newest first from SQL, reversed so charts plot oldest → newest.
    metrics = run_sql(
        """
        SELECT measured_at, load_mw, load_pct, voltage_kv, temperature_c,
               health_score, status
        FROM edsus.gridops.metrics
        WHERE site_id = :site
        ORDER BY measured_at DESC
        LIMIT 24
        """,
        [text_param("site", site_id)],
    )
    metrics.reverse()
    for metric in metrics:
        metric["measured_at"] = iso(metric.get("measured_at"))

    incidents = run_sql(
        """
        SELECT incident_id, opened_at, severity, incident_type, description, status
        FROM edsus.gridops.incidents
        WHERE site_id = :site
        ORDER BY opened_at DESC
        LIMIT 10
        """,
        [text_param("site", site_id)],
    )
    for incident in incidents:
        incident["opened_at"] = iso(incident.get("opened_at"))

    maintenance = run_sql(
        """
        SELECT event_id, scheduled_start, scheduled_end, maintenance_type,
               assigned_team, status
        FROM edsus.gridops.maintenance_events
        WHERE site_id = :site
        ORDER BY scheduled_start DESC
        LIMIT 5
        """,
        [text_param("site", site_id)],
    )
    for event in maintenance:
        event["scheduled_start"] = iso(event.get("scheduled_start"))
        event["scheduled_end"] = iso(event.get("scheduled_end"))

    return {
        "site": site,
        "metrics": metrics,
        "incidents": incidents,
        "maintenance": maintenance,
    }


# ---------------------------------------------------------------------------
# Routes
# ---------------------------------------------------------------------------
@app.route("/")
def index():
    return app.send_static_file("build/index.html")


@app.route("/api/grid/overview")
def grid_overview():
    """Grid-wide KPIs plus every site row, worst health first."""
    summary_rows = run_sql(
        """
        SELECT COUNT(*) AS total_sites,
               CAST(AVG(health_score) AS DECIMAL(5, 1)) AS avg_health,
               SUM(active_incidents) AS active_incidents,
               SUM(CASE WHEN status = 'Normal'   THEN 1 ELSE 0 END) AS normal_sites,
               SUM(CASE WHEN status = 'Warning'  THEN 1 ELSE 0 END) AS warning_sites,
               SUM(CASE WHEN status = 'Elevated' THEN 1 ELSE 0 END) AS elevated_sites
        FROM edsus.gridops.site_overview
        """
    )
    summary = summary_rows[0] if summary_rows else {}

    sites = run_sql(
        f"""
        SELECT {SITE_OVERVIEW_COLUMNS}
        FROM edsus.gridops.site_overview
        ORDER BY health_score ASC, site_id
        """
    )
    for row in sites:
        row["measured_at"] = iso(row.get("measured_at"))

    return jsonify({
        "summary": {
            "total_sites": as_int(summary.get("total_sites")),
            "avg_health": num(summary.get("avg_health")),
            "active_incidents": as_int(summary.get("active_incidents")),
            "normal_sites": as_int(summary.get("normal_sites")),
            "warning_sites": as_int(summary.get("warning_sites")),
            "elevated_sites": as_int(summary.get("elevated_sites")),
        },
        "sites": sites,
    })


@app.route("/api/grid/sites")
def grid_site_suggestions():
    """Autocomplete suggestions for the site search box."""
    query = (request.args.get("q") or "").strip()
    if len(query) < 2:
        return jsonify({"suggestions": []})

    rows = run_sql(
        """
        SELECT site_id, site_name, city, state_province
        FROM edsus.gridops.site_overview
        WHERE lower(site_name) LIKE concat('%', lower(:q), '%')
           OR lower(region)   LIKE concat('%', lower(:q), '%')
           OR lower(city)     LIKE concat('%', lower(:q), '%')
           OR lower(site_id)  LIKE concat('%', lower(:q), '%')
        ORDER BY site_name
        LIMIT 8
        """,
        [text_param("q", query)],
    )
    return jsonify({
        "suggestions": [
            {
                "site_id": row["site_id"],
                "label": f"{row['site_name']} — {row['city']}, {row['state_province']}",
            }
            for row in rows
        ]
    })


@app.route("/api/grid/lookup")
def grid_lookup():
    """Resolve free text (site name, city, region, or id) to a site detail payload."""
    query = (request.args.get("q") or "").strip()
    if not query:
        raise ValueError("Enter a site name, city, or region to search.")

    matches = run_sql(
        """
        SELECT site_id
        FROM edsus.gridops.site_overview
        WHERE lower(site_name) LIKE concat('%', lower(:q), '%')
           OR lower(region)   LIKE concat('%', lower(:q), '%')
           OR lower(city)     LIKE concat('%', lower(:q), '%')
           OR lower(site_id)  LIKE concat('%', lower(:q), '%')
        ORDER BY CASE WHEN lower(site_name) LIKE concat(lower(:q), '%') THEN 0 ELSE 1 END,
                 health_score ASC,
                 site_id
        LIMIT 1
        """,
        [text_param("q", query)],
    )
    if not matches:
        raise LookupError(f"No grid site matches '{query}'.")

    return jsonify(site_detail(matches[0]["site_id"]))


@app.route("/api/grid/site/<site_id>")
def grid_site(site_id: str):
    return jsonify(site_detail(site_id))


@app.route("/api/grid/incidents")
def grid_incidents():
    """Most recent incidents across the whole grid, for the activity feed."""
    rows = run_sql(
        """
        SELECT i.incident_id, i.site_id, s.site_name, s.region,
               i.opened_at, i.severity, i.incident_type, i.description, i.status
        FROM edsus.gridops.incidents AS i
        JOIN edsus.gridops.sites AS s ON i.site_id = s.site_id
        ORDER BY i.opened_at DESC
        LIMIT 15
        """
    )
    for row in rows:
        row["opened_at"] = iso(row.get("opened_at"))
    return jsonify({"incidents": rows})


@app.route("/api/grid/predict/<site_id>")
def grid_predict(site_id: str):
    """Predict a site's status with the edsus_ai_model serving endpoint.

    The model (RandomForestClassifier) takes the four telemetry features
    (load_mw, load_pct, voltage_kv, temperature_c) as a dataframe_records
    input and returns a predicted status of Normal, Warning, or Elevated.
    The endpoint scales to zero, so the first call after idle can take a
    couple of minutes while it wakes up.
    """
    latest_rows = run_sql(
        """
        SELECT load_mw, load_pct, voltage_kv, temperature_c, measured_at
        FROM edsus.gridops.metrics
        WHERE site_id = :site
        ORDER BY measured_at DESC
        LIMIT 1
        """,
        [text_param("site", site_id)],
    )
    if not latest_rows:
        raise LookupError(f"No recent telemetry for site '{site_id}' to predict from.")

    latest = latest_rows[0]
    features = {
        "load_mw": num(latest.get("load_mw")),
        "load_pct": num(latest.get("load_pct")),
        "voltage_kv": num(latest.get("voltage_kv")),
        "temperature_c": num(latest.get("temperature_c")),
    }
    if any(value is None for value in features.values()):
        raise ValueError("Latest telemetry is incomplete; cannot run a prediction.")

    try:
        response = session.post(
            f"{workspace_host()}/api/2.0/serving-endpoints/{SERVING_ENDPOINT}/invocations",
            headers=api_headers(),
            json={"dataframe_records": [features]},
            timeout=SERVING_HTTP_TIMEOUT,
        )
    except requests.RequestException as exc:
        raise RuntimeError("AI prediction service is unreachable. Please try again.") from exc

    if response.status_code in (401, 403):
        raise PermissionError("You do not have access to the AI model endpoint.")
    if response.status_code != 200:
        raise RuntimeError(
            "AI prediction service failed. The model may be waking up from scale-to-zero — "
            "try again in a minute."
        )

    predictions = response.json().get("predictions") or []
    if not predictions:
        raise RuntimeError("AI prediction service returned no prediction.")

    return jsonify({
        "site_id": site_id,
        "predicted_status": predictions[0],
        "features": features,
        "measured_at": iso(latest.get("measured_at")),
        "model": SERVING_ENDPOINT,
    })


# ---------------------------------------------------------------------------
# Error handling — every API failure returns JSON the frontend understands
# ---------------------------------------------------------------------------
@app.errorhandler(PermissionError)
def handle_permission_error(error):
    return jsonify({"error": str(error)}), 403


@app.errorhandler(LookupError)
def handle_lookup_error(error):
    return jsonify({"error": str(error)}), 404


@app.errorhandler(ValueError)
def handle_value_error(error):
    return jsonify({"error": str(error)}), 400


@app.errorhandler(RuntimeError)
def handle_runtime_error(error):
    return jsonify({"error": str(error)}), 502


@app.errorhandler(Exception)
def handle_unexpected_error(error):
    if isinstance(error, HTTPException):
        return jsonify({"error": error.description}), error.code
    return jsonify({"error": "Unexpected error while processing this request."}), 500

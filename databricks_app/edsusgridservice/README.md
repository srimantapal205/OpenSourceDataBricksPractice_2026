# Grid Bricks — EDSUS Grid Operations

A Databricks App (Flask backend + React/Vite frontend) that serves the EDSUS
grid-operations demo data from Unity Catalog with AI status predictions —
built with the same architecture as the `nationalweatherservice` app in this
repository.

## What it shows

- Grid-wide KPIs (sites, active incidents, average health, warning/elevated
  counts) from `edsus.gridops.site_overview`
- Site lookup by name, city, region, or id — current telemetry (load, voltage,
  temperature, capacity, criticality), health score, recent incidents, and
  maintenance events
- A live feed of the latest incidents across the grid
- **Predict status with AI**: sends a site's latest telemetry
  (load_mw, load_pct, voltage_kv, temperature_c) to the `edsus_ai_model`
  Model Serving endpoint (RandomForestClassifier) and shows the predicted
  Normal / Warning / Elevated status

## Authorization

The app stores no credentials. The Databricks Apps runtime forwards the
signed-in user's token (`x-forwarded-access-token`), and every query runs
with that user's permissions. Viewers need:

- `SELECT` on `edsus.gridops` tables
- `CAN USE` on the SQL warehouse (`GRID_SQL_WAREHOUSE_ID` in `app.yaml`)
- Query permission on the `edsus_ai_model` serving endpoint (for predictions)

## Layout

```
app.yaml          gunicorn entrypoint (backend.app_logging:app) + env vars
requirements.txt  Flask, requests, gunicorn
backend/          Flask API (app.py = clean, app_logging.py = instrumented)
frontend/         React source (Vite root)
static/           styles.css + favicon; build/ holds the compiled frontend
```

## Development

```bash
npm install          # also builds the frontend (postinstall → vite build)
npm run dev          # Vite dev server, proxies /api to 127.0.0.1:8000
pip install -r requirements.txt
python -m backend.app_logging   # or: gunicorn backend.app_logging:app
```

The compiled frontend in `static/build/` must stay committed in Git: this
workspace deploys Databricks Apps from the Git source, and the root
`.gitignore` has negation lines so `build/` is not excluded.

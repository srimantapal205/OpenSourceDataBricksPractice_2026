"""Grid Bricks — observability variant.

Instrumented wrapper around backend/app.py (gunicorn serves this module,
exactly like the National Weather Service app). Same WSGI app, plus
request-boundary logging: every request is logged on arrival and on
completion with status and duration, so the app's log stream shows real
production signal (which endpoints are used, how slow warehouse queries
are, where errors come from) without touching the clean implementation.

Levels follow the usual convention: INFO for normal operation, WARNING
for client errors (4xx), ERROR never swallowed for server failures —
the generic handler in app.py converts those to JSON 500s, and the
after_request hook here logs them.
"""
import logging
import sys
import time

from flask import request

from backend.app import APP_NAME, SERVING_ENDPOINT, WAREHOUSE_ID, app

# ---------------------------------------------------------------------------
# Logger setup — single stdout handler with timestamp / level / message format.
# propagate=False keeps our records out of the root logger to avoid duplicates
# when something else (gunicorn, Flask's default handler) also writes to stdout.
# ---------------------------------------------------------------------------
logger = logging.getLogger(APP_NAME)
logger.setLevel(logging.INFO)
logger.propagate = False

if not logger.handlers:
    handler = logging.StreamHandler(sys.stdout)
    handler.setLevel(logging.INFO)
    handler.setFormatter(
        logging.Formatter("[%(asctime)s] [%(name)s] [%(levelname)s] %(message)s")
    )
    logger.addHandler(handler)

logger.info(
    "grid app initialized warehouse_id=%s serving_endpoint=%s",
    WAREHOUSE_ID,
    SERVING_ENDPOINT,
)


@app.before_request
def _log_request_start():
    request._grid_started_at = time.perf_counter()
    if request.path.startswith("/api/"):
        logger.info("request start %s %s", request.method, request.path)


@app.after_request
def _log_request_complete(response):
    elapsed_ms = round(
        (time.perf_counter() - getattr(request, "_grid_started_at", time.perf_counter()))
        * 1000
    )
    level = logging.INFO if response.status_code < 400 else logging.WARNING
    logger.log(
        level,
        "request done %s %s -> %s (%dms)",
        request.method,
        request.path,
        response.status_code,
        elapsed_ms,
    )
    return response

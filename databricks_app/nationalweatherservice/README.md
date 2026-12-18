# National Weather Service App

A Databricks App with a React frontend and a Flask backend. Search for current
conditions in US cities using the National Weather Service API.

## Structure

- `backend/` — Flask backend. `app_logging.py` is the instrumented runtime;
  `app.py` is the base version.
- `frontend/` — React + Vite source, built into `static/build/`.
- `static/` — styles and the built frontend served by Flask.
- `app.yaml` + `requirements.txt` — runtime manifest and Python dependencies
  (must stay at the app root for Databricks Apps).

## Run locally

Install the frontend dependencies and build the React app:

```bash
npm install
```

`npm install` runs the production build automatically. Install the Python
dependencies, then start the backend:

```bash
pip install -r requirements.txt
python backend/app.py
```

For frontend development with Vite's hot reload, run `npm run dev` in a second
terminal. The development server proxies `/api` requests to Flask on port 8000.

## Deploy

Use `databricks_app/nationalweatherservice` as the Git source-code path (no
leading slash). The app reads its port from `DATABRICKS_APP_PORT`.

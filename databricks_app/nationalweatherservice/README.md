# National Weather Service App

A minimal Databricks App that displays forecast periods from the National Weather Service API for Washington, DC.

## Run locally

```bash
python weather.py
```

## Deploy

Use `databricks_app/nationalweatherservice` as the Git source-code path (no leading slash). The app reads its port from `DATABRICKS_APP_PORT`.

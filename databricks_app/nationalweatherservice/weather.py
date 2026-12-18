import os

import requests
from fastapi import FastAPI
import uvicorn

app = FastAPI(title="National Weather Service")

NWS_POINT = "38.8977,-77.0365"
NWS_HEADERS = {
    "User-Agent": "nationalweatherservice-databricks-app/1.0 (Databricks Apps demo)"
}


@app.get("/")
def forecast():
    url = f"https://api.weather.gov/points/{NWS_POINT}/forecast"
    response = requests.get(url, headers=NWS_HEADERS, timeout=15)
    response.raise_for_status()
    return response.json().get("properties", {}).get("periods", [])[:8]


if __name__ == "__main__":
    uvicorn.run(app, host="0.0.0.0", port=int(os.environ.get("DATABRICKS_APP_PORT", "8000")))

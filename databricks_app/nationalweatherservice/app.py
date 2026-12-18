import os

import requests
from fastapi import FastAPI
from fastapi.responses import HTMLResponse
import uvicorn

app = FastAPI(title="National Weather Service")

NWS_POINT = "38.8977,-77.0365"  # Washington, DC
NWS_HEADERS = {
    "User-Agent": "nationalweatherservice-databricks-app/1.0 (Databricks Apps demo)"
}


@app.get("/", response_class=HTMLResponse)
def forecast():
    url = f"https://api.weather.gov/points/{NWS_POINT}/forecast"
    try:
        response = requests.get(url, headers=NWS_HEADERS, timeout=15)
        response.raise_for_status()
        periods = response.json().get("properties", {}).get("periods", [])[:8]
    except requests.RequestException:
        periods = []

    cards = "".join(
        f"""
        <article>
          <h3>{period.get('name', 'Unknown period')}</h3>
          <p>{period.get('detailedForecast', period.get('shortForecast', ''))}</p>
          <p><strong>Temperature:</strong> {period.get('temperature', 'N/A')} °{period.get('temperatureUnit', 'F')} ·
             <strong>Wind:</strong> {period.get('windSpeed', 'N/A')} {period.get('windDirection', '')}</p>
        </article>""
        for period in periods
    )

    if not cards:
        cards = "<p>No forecast data is available. Check the National Weather Service API and try again.</p>"

    return """
    <html lang="en">
      <head>
        <title>National Weather Service Forecast</title>
      </head>
      <body>
        <header><h1>National Weather Service</h1><p>Latest forecast for Washington, DC</p></header>
        <main>""" + cards + """</main>
        <footer>Source: api.weather.gov · Data may not be used to protect life or property.</footer>
      </body>
    </html>"""


if __name__ == "__main__":
    uvicorn.run(app, host="0.0.0.0", port=int(os.environ.get("DATABRICKS_APP_PORT", "8000")))

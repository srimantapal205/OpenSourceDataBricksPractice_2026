import { useEffect, useState } from "react";
import WeatherHeader from "./WeatherHeader.jsx";

const EXAMPLE_CITIES = ["Boston", "Seattle", "Miami"];

function formatObservationTime(value) {
  if (!value) return null;

  const date = new Date(value);
  if (Number.isNaN(date.getTime())) return null;

  return new Intl.DateTimeFormat("en-US", {
    dateStyle: "medium",
    timeStyle: "short",
  }).format(date);
}

function WeatherCard({ weather }) {
  const temperatureUnit = weather.temperature_unit || "";
  const windUnit = weather.wind_unit || "";
  const observedAt = formatObservationTime(weather.observed_at);
  const metrics = [
    weather.feels_like != null &&
      `Feels like ${weather.feels_like}${temperatureUnit}${weather.feels_like_celsius != null ? ` || ${weather.feels_like_celsius}°C` : ""}`,
    weather.humidity != null && `Humidity ${weather.humidity}%`,
    weather.wind_speed != null &&
      `Wind ${weather.wind_speed} ${windUnit}${weather.wind_direction ? ` ${weather.wind_direction}` : ""}`,
  ].filter(Boolean);

  return (
    <section className="card result-card" aria-live="polite">
      <div className="weather-layout">
        {weather.icon_url && (
          <img
            className="weather-icon"
            src={weather.icon_url}
            alt={weather.condition || "Current weather"}
          />
        )}
        <div>
          <p className="eyebrow">{weather.source || "Current conditions"}</p>
          <h2 className="location">{weather.location}</h2>
          {weather.temperature != null && (
            <div className="temperature">
              <span>
                {weather.temperature}
                {temperatureUnit}
              </span>
              {weather.temperature_celsius != null && (
                <span className="temperature-secondary">
                  || {weather.temperature_celsius}°C
                </span>
              )}
            </div>
          )}
          {weather.condition && <p className="condition">{weather.condition}</p>}
          {metrics.length > 0 && (
            <div className="metrics" aria-label="Weather details">
              {metrics.map((metric) => (
                <span key={metric}>{metric}</span>
              ))}
            </div>
          )}
          {observedAt && <p className="updated-at">Observed {observedAt}</p>}
        </div>
      </div>
    </section>
  );
}

export default function App() {
  const [city, setCity] = useState("");
  const [weather, setWeather] = useState(null);
  const [error, setError] = useState("");
  const [loading, setLoading] = useState(false);
  const [citySuggestions, setCitySuggestions] = useState([]);
  const [suggestionError, setSuggestionError] = useState("");

  useEffect(() => {
    const query = city.trim();
    if (loading || query.length < 2 || /,\s*[a-z]{2}$/i.test(query)) {
      setCitySuggestions([]);
      setSuggestionError("");
      return;
    }

    const controller = new AbortController();
    const timeoutId = setTimeout(async () => {
      try {
        const response = await fetch(
          `/api/weather/cities?q=${encodeURIComponent(query)}`,
          { signal: controller.signal },
        );
        if (!response.ok) {
          throw new Error(`City suggestions request failed with ${response.status}.`);
        }

        const data = await response.json();
        if (!Array.isArray(data.suggestions)) {
          throw new Error("City suggestions response has an invalid format.");
        }
        setCitySuggestions(data.suggestions);
        setSuggestionError("");
      } catch (requestError) {
        if (requestError.name === "AbortError") return;
        console.error("City suggestions request failed.", requestError);
        setCitySuggestions([]);
        setSuggestionError("City suggestions are unavailable. You can still search.");
      }
    }, 250);

    return () => {
      clearTimeout(timeoutId);
      controller.abort();
    };
  }, [city, loading]);

  async function lookupCity(cityName) {
    const query = cityName.trim();
    if (!query || loading) return;

    setCity(query);
    setWeather(null);
    setError("");
    setLoading(true);

    let response;
    try {
      response = await fetch(
        `/api/weather/conditions?city=${encodeURIComponent(query)}`,
      );
    } catch (requestError) {
      console.error("Weather request failed.", requestError);
      setError("Weather service is unreachable. Please try again.");
      setLoading(false);
      return;
    }

    let data;
    try {
      data = await response.json();
    } catch (parseError) {
      console.error("Weather service returned invalid JSON.", parseError);
      setError("Weather service returned an unreadable response. Please try again.");
      setLoading(false);
      return;
    }

    if (!response.ok) {
      setError(data.error || "Weather lookup failed. Please try again.");
      setLoading(false);
      return;
    }

    setWeather(data);
    setLoading(false);
  }

  function handleSubmit(event) {
    event.preventDefault();
    lookupCity(city);
  }

  return (
    <main className="page">
      <header className="hero">
        <WeatherHeader />
        <p className="eyebrow">Local conditions, made clear</p>
        <p className="lede">
          Get current conditions for cities across the United States, powered by
          the National Weather Service.
        </p>
      </header>

      <section className="card" aria-label="Look up weather">
        <form className="lookup" onSubmit={handleSubmit}>
          <label htmlFor="city">Find a city</label>
          <div className="lookup-row">
            <input
              id="city"
              name="city"
              type="search"
              list="city-suggestions"
              autoComplete="address-level2"
              placeholder="Try Boston, Seattle, or Miami"
              value={city}
              onChange={(event) => setCity(event.target.value)}
              required
              disabled={loading}
            />
            <datalist id="city-suggestions">
              {citySuggestions.map((suggestion) => (
                <option key={suggestion.label} value={suggestion.label} />
              ))}
            </datalist>
            <button type="submit" disabled={loading || !city.trim()}>
              {loading ? "Checking..." : "Get conditions"}
            </button>
          </div>
          {suggestionError && (
            <p className="suggestion-error" role="status">
              {suggestionError}
            </p>
          )}
        </form>
        <div className="examples" aria-label="Example cities">
          <span>Popular:</span>
          {EXAMPLE_CITIES.map((example) => (
            <button
              key={example}
              type="button"
              disabled={loading}
              onClick={() => lookupCity(example)}
            >
              {example}
            </button>
          ))}
        </div>
      </section>

      {loading && (
        <section className="card result result-card" role="status" aria-live="polite">
          <p className="status-message">
            <span className="spinner" aria-hidden="true" />
            Loading current conditions for {city}...
          </p>
        </section>
      )}
      {error && (
        <section className="card result result-card error" role="alert">
          <p className="status-message">{error}</p>
        </section>
      )}
      {weather && <div className="result"><WeatherCard weather={weather} /></div>}

      <footer className="footnote">
        Weather data:{" "}
        <a href="https://www.weather.gov" rel="noreferrer">
          National Weather Service
        </a>
        {" · "}Geocoding data ©{" "}
        <a href="https://www.geonames.org" rel="noreferrer">
          GeoNames
        </a>
        {" ("}
        <a href="https://creativecommons.org/licenses/by/4.0/" rel="noreferrer">
          CC BY 4.0
        </a>
        {")"}
      </footer>
    </main>
  );
}

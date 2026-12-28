import { useEffect, useState } from "react";
import GridHeader from "./GridHeader.jsx";

const EXAMPLE_SITES = ["Red Mesa Substation", "Copper Peak", "Mojave Vista"];

function formatTimestamp(value) {
  if (!value) return null;

  const date = new Date(value);
  if (Number.isNaN(date.getTime())) return null;

  return new Intl.DateTimeFormat("en-US", {
    dateStyle: "medium",
    timeStyle: "short",
  }).format(date);
}

const STATUS_CLASS = { Normal: "normal", Warning: "warning", Elevated: "elevated" };
const SEVERITY_CLASS = { Critical: "critical", High: "high", Medium: "medium", Low: "low" };

function StatusBadge({ status }) {
  if (!status) return null;
  return (
    <span className={`badge status-badge ${STATUS_CLASS[status] || ""}`}>
      {status}
    </span>
  );
}

function SeverityBadge({ severity }) {
  if (!severity) return null;
  return (
    <span className={`badge severity-badge ${SEVERITY_CLASS[severity] || ""}`}>
      {severity}
    </span>
  );
}

function IncidentItem({ incident, showSite }) {
  return (
    <li className="incident">
      <div className="incident-top">
        <SeverityBadge severity={incident.severity} />
        <span className="incident-type">{incident.incident_type}</span>
        {showSite && incident.site_name && (
          <span className="incident-site">{incident.site_name}</span>
        )}
        <span
          className={`badge state-badge ${incident.status === "Resolved" ? "resolved" : ""}`}
        >
          {incident.status}
        </span>
      </div>
      {incident.description && (
        <p className="incident-description">{incident.description}</p>
      )}
      <p className="incident-meta">Opened {formatTimestamp(incident.opened_at)}</p>
    </li>
  );
}

function KpiRow({ summary }) {
  if (!summary) return null;

  const items = [
    { label: "Sites monitored", value: summary.total_sites },
    { label: "Active incidents", value: summary.active_incidents },
    { label: "Avg health score", value: summary.avg_health },
    {
      label: "Warning / Elevated sites",
      value: `${summary.warning_sites} / ${summary.elevated_sites}`,
    },
  ];

  return (
    <div className="kpi-row" aria-label="Grid summary">
      {items.map((item) => (
        <div className="kpi" key={item.label}>
          <span className="kpi-value">{item.value}</span>
          <span className="kpi-label">{item.label}</span>
        </div>
      ))}
    </div>
  );
}

function SiteCard({ data, onPredict, prediction, predicting }) {
  const { site, incidents, maintenance } = data;
  const pills = [
    site.load_mw != null &&
      `Load ${site.load_mw} MW (${site.load_pct}%)`,
    site.voltage_kv != null && `Voltage ${site.voltage_kv} kV`,
    site.temperature_c != null && `Equipment ${site.temperature_c}°C`,
    site.capacity_mw != null && `Capacity ${site.capacity_mw} MW`,
    site.criticality && `Criticality ${site.criticality}`,
    site.active_incidents != null &&
      `${site.active_incidents} active ${
        site.active_incidents === 1 ? "incident" : "incidents"
      }`,
  ].filter(Boolean);
  const measuredAt = formatTimestamp(site.measured_at);

  return (
    <section className="card result-card" aria-live="polite">
      <div className="site-layout">
        <div className="health-dial">
          <span className="health-value">{site.health_score}</span>
          <span className="health-unit">health</span>
        </div>
        <div>
          <p className="eyebrow">
            {site.region} · {site.site_type}
          </p>
          <h2 className="location">{site.site_name}</h2>
          <p className="condition">
            {site.city}, {site.state_province} · <StatusBadge status={site.status} />
          </p>
          {pills.length > 0 && (
            <div className="metrics" aria-label="Site telemetry">
              {pills.map((pill) => (
                <span key={pill}>{pill}</span>
              ))}
            </div>
          )}
          <div className="predict-row">
            <button
              type="button"
              className="predict-button"
              onClick={onPredict}
              disabled={predicting}
            >
              {predicting ? "Predicting..." : "Predict status with AI"}
            </button>
            {prediction && !prediction.error && (
              <p className="prediction">
                AI model predicts <StatusBadge status={prediction.predicted_status} />{" "}
                from telemetry at {formatTimestamp(prediction.measured_at)}
              </p>
            )}
            {prediction && prediction.error && (
              <p className="prediction-error" role="alert">
                {prediction.error}
              </p>
            )}
          </div>
          {measuredAt && <p className="updated-at">Measured {measuredAt}</p>}
        </div>
      </div>

      {incidents.length > 0 && (
        <div className="card-subsection">
          <h3>Recent incidents</h3>
          <ul className="incident-list">
            {incidents.map((incident) => (
              <IncidentItem key={incident.incident_id} incident={incident} />
            ))}
          </ul>
        </div>
      )}

      {maintenance.length > 0 && (
        <div className="card-subsection">
          <h3>Maintenance</h3>
          <ul className="maintenance-list">
            {maintenance.map((event) => (
              <li key={event.event_id}>
                <span className="maintenance-type">{event.maintenance_type}</span>
                <span className="maintenance-team">{event.assigned_team}</span>
                <span className="badge state-badge">
                  {event.status}
                </span>
                <span className="incident-meta">
                  {formatTimestamp(event.scheduled_start)} →{" "}
                  {formatTimestamp(event.scheduled_end)}
                </span>
              </li>
            ))}
          </ul>
        </div>
      )}
    </section>
  );
}

export default function App() {
  const [query, setQuery] = useState("");
  const [suggestions, setSuggestions] = useState([]);
  const [suggestionError, setSuggestionError] = useState("");
  const [result, setResult] = useState(null);
  const [error, setError] = useState("");
  const [loading, setLoading] = useState(false);
  const [overview, setOverview] = useState(null);
  const [overviewError, setOverviewError] = useState("");
  const [incidents, setIncidents] = useState([]);
  const [predicting, setPredicting] = useState(false);
  const [prediction, setPrediction] = useState(null);

  // Load the grid summary and incident feed once on mount.
  useEffect(() => {
    (async () => {
      try {
        const response = await fetch("/api/grid/overview");
        if (!response.ok) throw new Error(`Overview request failed with ${response.status}.`);
        setOverview(await response.json());
      } catch (overviewError) {
        console.error("Overview request failed.", overviewError);
        setOverviewError(
          "Grid summary is unavailable. Site search may still work."
        );
      }

      try {
        const response = await fetch("/api/grid/incidents");
        if (!response.ok) throw new Error(`Incidents request failed with ${response.status}.`);
        const data = await response.json();
        if (!Array.isArray(data.incidents)) throw new Error("Invalid incidents response.");
        setIncidents(data.incidents);
      } catch (incidentsError) {
        console.error("Incidents request failed.", incidentsError);
      }
    })();
  }, []);

  // Debounced site suggestions, same pattern as the weather app's city search.
  useEffect(() => {
    const trimmed = query.trim();
    if (loading || trimmed.length < 2) {
      setSuggestions([]);
      setSuggestionError("");
      return;
    }

    const controller = new AbortController();
    const timeoutId = setTimeout(async () => {
      try {
        const response = await fetch(
          `/api/grid/sites?q=${encodeURIComponent(trimmed)}`,
          { signal: controller.signal },
        );
        if (!response.ok) {
          throw new Error(`Site suggestions request failed with ${response.status}.`);
        }

        const data = await response.json();
        if (!Array.isArray(data.suggestions)) {
          throw new Error("Site suggestions response has an invalid format.");
        }
        setSuggestions(data.suggestions);
        setSuggestionError("");
      } catch (requestError) {
        if (requestError.name === "AbortError") return;
        console.error("Site suggestions request failed.", requestError);
        setSuggestions([]);
        setSuggestionError("Site suggestions are unavailable. You can still search.");
      }
    }, 250);

    return () => {
      clearTimeout(timeoutId);
      controller.abort();
    };
  }, [query, loading]);

  async function lookupSite(name) {
    const trimmed = name.trim();
    if (!trimmed || loading) return;

    setQuery(trimmed);
    setResult(null);
    setError("");
    setPrediction(null);
    setLoading(true);

    let response;
    try {
      response = await fetch(`/api/grid/lookup?q=${encodeURIComponent(trimmed)}`);
    } catch (requestError) {
      console.error("Site lookup failed.", requestError);
      setError("Grid service is unreachable. Please try again.");
      setLoading(false);
      return;
    }

    let data = {};
    try {
      data = await response.json();
    } catch (parseError) {
      console.error("Grid service returned invalid JSON.", parseError);
      setError("Grid service returned an unreadable response. Please try again.");
      setLoading(false);
      return;
    }

    if (!response.ok) {
      setError(data.error || "Site lookup failed. Please try again.");
      setLoading(false);
      return;
    }

    setResult(data);
    setLoading(false);
  }

  async function runPrediction() {
    if (!result || predicting) return;

    setPredicting(true);
    setPrediction(null);
    try {
      const response = await fetch(
        `/api/grid/predict/${encodeURIComponent(result.site.site_id)}`,
      );
      const data = await response.json();
      if (!response.ok) {
        setPrediction({ error: data.error || "Prediction failed. Please try again." });
      } else {
        setPrediction(data);
      }
    } catch (requestError) {
      console.error("Prediction request failed.", requestError);
      setPrediction({ error: "Prediction service is unreachable." });
    } finally {
      setPredicting(false);
    }
  }

  function handleSubmit(event) {
    event.preventDefault();
    lookupSite(query);
  }

  return (
    <main className="page">
      <header className="hero">
        <GridHeader />
        <p className="eyebrow">Grid operations, made clear</p>
        <p className="lede">
          Live health for substations, switching yards, and relay points across
          the EDSUS network — served straight from Unity Catalog, with AI
          status predictions from the grid-ops model.
        </p>
      </header>

      {overview && <KpiRow summary={overview.summary} />}
      {overviewError && <p className="overview-error">{overviewError}</p>}

      <section className="card" aria-label="Look up a grid site">
        <form className="lookup" onSubmit={handleSubmit}>
          <label htmlFor="site">Find a site</label>
          <div className="lookup-row">
            <input
              id="site"
              name="site"
              type="search"
              list="site-suggestions"
              autoComplete="off"
              placeholder="Try Red Mesa Substation, Copper Peak, or Mojave Vista"
              value={query}
              onChange={(event) => setQuery(event.target.value)}
              required
              disabled={loading}
            />
            <datalist id="site-suggestions">
              {suggestions.map((suggestion) => (
                <option key={suggestion.label} value={suggestion.label} />
              ))}
            </datalist>
            <button type="submit" disabled={loading || !query.trim()}>
              {loading ? "Checking..." : "Get status"}
            </button>
          </div>
          {suggestionError && (
            <p className="suggestion-error" role="status">
              {suggestionError}
            </p>
          )}
        </form>
        <div className="examples" aria-label="Example sites">
          <span>Popular:</span>
          {EXAMPLE_SITES.map((example) => (
            <button
              key={example}
              type="button"
              disabled={loading}
              onClick={() => lookupSite(example)}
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
            Loading status for {query}...
          </p>
        </section>
      )}
      {error && (
        <section className="card result result-card error" role="alert">
          <p className="status-message">{error}</p>
        </section>
      )}
      {result && (
        <div className="result">
          <SiteCard
            data={result}
            onPredict={runPrediction}
            prediction={prediction}
            predicting={predicting}
          />
        </div>
      )}

      {incidents.length > 0 && (
        <section className="card feed" aria-label="Recent grid incidents">
          <h3>Latest grid incidents</h3>
          <ul className="incident-list">
            {incidents.map((incident) => (
              <IncidentItem key={incident.incident_id} incident={incident} showSite />
            ))}
          </ul>
        </section>
      )}

      <footer className="footnote">
        Grid data: EDSUS grid operations (edsus.gridops in Unity Catalog) · AI
        status predictions from the edsus_ai_model serving endpoint
      </footer>
    </main>
  );
}

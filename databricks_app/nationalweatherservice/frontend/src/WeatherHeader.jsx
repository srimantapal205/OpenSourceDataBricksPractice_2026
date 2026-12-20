import { useEffect, useState } from "react";

const dateFormatter = new Intl.DateTimeFormat(undefined, {
  weekday: "long",
  month: "long",
  day: "numeric",
  year: "numeric",
});

const timeFormatter = new Intl.DateTimeFormat(undefined, {
  hour: "numeric",
  minute: "2-digit",
  second: "2-digit",
});

export default function WeatherHeader() {
  const [now, setNow] = useState(() => new Date());

  useEffect(() => {
    const intervalId = window.setInterval(() => setNow(new Date()), 1000);
    return () => window.clearInterval(intervalId);
  }, []);

  return (
    <div className="hero-heading">
      <div>
        <h1>Weather Bricks</h1>
        <p className="live-clock" aria-live="off">
          <time dateTime={now.toISOString()}>{dateFormatter.format(now)}</time>
          <span aria-hidden="true">·</span>
          <time dateTime={now.toISOString()}>{timeFormatter.format(now)}</time>
        </p>
      </div>
    </div>
  );
}

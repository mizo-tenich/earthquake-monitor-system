"""Earthquake Monitor API + minimal web UI.

Read-only service backed by RDS. It is fully decoupled from the USGS API: if
ingestion stalls the service keeps serving the last-known data (the UI surfaces
a staleness banner), which is the system's graceful-degradation behaviour.
"""

import os
import ssl

import pg8000.native
from fastapi import FastAPI, Query
from fastapi.responses import HTMLResponse, JSONResponse

DB_HOST = os.environ["DB_HOST"]
DB_PORT = int(os.environ.get("DB_PORT", "5432"))
DB_NAME = os.environ.get("DB_NAME", "earthquake")
DB_USER = os.environ["DB_USER"]
DB_PASSWORD = os.environ["DB_PASSWORD"]

app = FastAPI(title="Earthquake Monitor", version="1.0.0")

SCHEMA = """
CREATE TABLE IF NOT EXISTS earthquakes (
    id TEXT PRIMARY KEY,
    magnitude DOUBLE PRECISION,
    place TEXT,
    event_time TIMESTAMPTZ NOT NULL,
    updated_at TIMESTAMPTZ,
    longitude DOUBLE PRECISION,
    latitude DOUBLE PRECISION,
    depth DOUBLE PRECISION,
    tsunami INTEGER DEFAULT 0,
    felt INTEGER,
    url TEXT,
    ingested_at TIMESTAMPTZ NOT NULL DEFAULT now()
);
"""


def _connect():
    ssl_ctx = ssl.create_default_context()
    ca = os.environ.get("DB_SSL_CA")
    if ca and os.path.exists(ca):
        ssl_ctx.load_verify_locations(ca)
    else:
        ssl_ctx.check_hostname = False
        ssl_ctx.verify_mode = ssl.CERT_NONE
    return pg8000.native.Connection(
        user=DB_USER,
        password=DB_PASSWORD,
        host=DB_HOST,
        port=DB_PORT,
        database=DB_NAME,
        ssl_context=ssl_ctx,
        timeout=5,
    )


def query(sql, **params):
    conn = _connect()
    try:
        rows = conn.run(sql, **params)
        cols = [c["name"] for c in conn.columns]
        return [dict(zip(cols, row)) for row in rows]
    finally:
        conn.close()


@app.on_event("startup")
def ensure_schema():
    # Idempotent; avoids 500s if the app starts before the first ingestion run.
    try:
        conn = _connect()
        try:
            conn.run(SCHEMA)
        finally:
            conn.close()
    except Exception as exc:  # pragma: no cover - best effort
        print(f"schema bootstrap skipped: {exc}")


# --- Health endpoints ----------------------------------------------------
@app.get("/health/live")
def live():
    """Liveness: no dependencies, used by the container/ALB health check."""
    return {"status": "alive"}


@app.get("/health/ready")
def ready():
    """Readiness: verifies DB connectivity and reports data freshness."""
    try:
        rows = query("SELECT extract(epoch FROM now() - max(event_time)) AS lag FROM earthquakes")
        lag = rows[0]["lag"] if rows else None
        return {"status": "ready", "data_freshness_seconds": lag}
    except Exception as exc:
        return JSONResponse(status_code=503, content={"status": "not_ready", "detail": str(exc)})


# --- Feature 1: latest significant quakes (mag > 4.0, last 24h) ----------
@app.get("/api/v1/quakes/significant")
def significant():
    rows = query(
        """
        SELECT id, magnitude, place, event_time, longitude, latitude, depth, url
        FROM earthquakes
        WHERE magnitude > 4.0 AND event_time >= now() - interval '24 hours'
        ORDER BY event_time DESC
        """
    )
    return {"count": len(rows), "quakes": rows}


# --- Feature 2: weekly averages (avg daily quakes, last 7 days) ----------
@app.get("/api/v1/quakes/weekly-average")
def weekly_average():
    per_day = query(
        """
        SELECT date_trunc('day', event_time) AS day, count(*) AS count
        FROM earthquakes
        WHERE event_time >= now() - interval '7 days'
        GROUP BY 1 ORDER BY 1
        """
    )
    total = sum(r["count"] for r in per_day)
    return {
        "avg_quakes_per_day": round(total / 7.0, 2),
        "total_last_7_days": total,
        "per_day": per_day,
    }


# --- Feature 3: historical search (top N largest, last N days) -----------
@app.get("/api/v1/quakes/top")
def top(days: int = Query(30, ge=1, le=365), limit: int = Query(5, ge=1, le=100)):
    rows = query(
        f"""
        SELECT id, magnitude, place, event_time, url
        FROM earthquakes
        WHERE event_time >= now() - interval '{days} days'
        ORDER BY magnitude DESC NULLS LAST
        LIMIT :limit
        """,
        limit=limit,
    )
    return {"days": days, "limit": limit, "quakes": rows}


# --- Minimal web page ----------------------------------------------------
@app.get("/", response_class=HTMLResponse)
def index():
    return INDEX_HTML


INDEX_HTML = """<!doctype html>
<html lang="en">
<head>
  <meta charset="utf-8"/>
  <meta name="viewport" content="width=device-width, initial-scale=1"/>
  <title>Global Earthquake Monitor</title>
  <style>
    body { font-family: system-ui, sans-serif; margin: 2rem; color: #1c1e21; }
    h1 { margin-bottom: .25rem; }
    section { margin: 1.5rem 0; }
    table { border-collapse: collapse; width: 100%; }
    th, td { border-bottom: 1px solid #ddd; padding: .4rem .6rem; text-align: left; font-size: .9rem; }
    th { background: #f5f6f7; }
    .metric { font-size: 2rem; font-weight: 700; }
    .banner { background: #ffe8cc; padding: .6rem 1rem; border-radius: 6px; display: none; }
  </style>
</head>
<body>
  <h1>Global Earthquake Monitor</h1>
  <div id="stale" class="banner">Data may be stale - ingestion lag is high.</div>

  <section>
    <h2>Weekly average (last 7 days)</h2>
    <div class="metric" id="avg">-</div>
    <div>average earthquakes per day (<span id="total">-</span> total)</div>
  </section>

  <section>
    <h2>Latest significant quakes (M &gt; 4.0, last 24h)</h2>
    <table><thead><tr><th>Time (UTC)</th><th>Mag</th><th>Place</th></tr></thead>
    <tbody id="significant"></tbody></table>
  </section>

  <section>
    <h2>Top 5 largest (last 30 days)</h2>
    <table><thead><tr><th>Time (UTC)</th><th>Mag</th><th>Place</th></tr></thead>
    <tbody id="top"></tbody></table>
  </section>

  <script>
    const fmt = t => t ? new Date(t).toISOString().replace('T',' ').slice(0,19) : '';
    async function j(u){ const r = await fetch(u); return r.json(); }
    (async () => {
      const wa = await j('/api/v1/quakes/weekly-average');
      document.getElementById('avg').textContent = wa.avg_quakes_per_day;
      document.getElementById('total').textContent = wa.total_last_7_days;

      const sig = await j('/api/v1/quakes/significant');
      document.getElementById('significant').innerHTML = sig.quakes.map(q =>
        `<tr><td>${fmt(q.event_time)}</td><td>${q.magnitude}</td><td>${q.place ?? ''}</td></tr>`).join('');

      const top = await j('/api/v1/quakes/top');
      document.getElementById('top').innerHTML = top.quakes.map(q =>
        `<tr><td>${fmt(q.event_time)}</td><td>${q.magnitude}</td><td>${q.place ?? ''}</td></tr>`).join('');

      const rd = await j('/health/ready');
      if (rd.data_freshness_seconds && rd.data_freshness_seconds > 900)
        document.getElementById('stale').style.display = 'block';
    })().catch(e => console.error(e));
  </script>
</body>
</html>"""

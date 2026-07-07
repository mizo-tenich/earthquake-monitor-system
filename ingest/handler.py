"""USGS earthquake ingestion Lambda.

On each scheduled run it fetches the USGS GeoJSON feed and upserts events into
RDS (idempotent on the USGS event id). It also publishes an
``IngestionLagSeconds`` metric so the ingestion-freshness SLO can be measured.

Invoke with ``{"backfill_days": N}`` to backfill history day-by-day (used once
after first deploy to populate the 30-day window).
"""

import datetime as dt
import json
import os
import ssl
import urllib.error
import urllib.request

import boto3
import pg8000.native

DB_HOST = os.environ["DB_HOST"]
DB_PORT = int(os.environ.get("DB_PORT", "5432"))
DB_NAME = os.environ.get("DB_NAME", "earthquake")
DB_SECRET_ARN = os.environ["DB_SECRET_ARN"]
USGS_FEED_URL = os.environ.get(
    "USGS_FEED_URL",
    "https://earthquake.usgs.gov/earthquakes/feed/v1.0/summary/all_day.geojson",
)
QUERY_API = "https://earthquake.usgs.gov/fdsnws/event/1/query"
METRIC_NAMESPACE = os.environ.get("METRIC_NAMESPACE", "EarthquakeMonitor")
HTTP_TIMEOUT = 25

_secret_cache = None
_cw = boto3.client("cloudwatch")
_sm = boto3.client("secretsmanager")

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
CREATE INDEX IF NOT EXISTS idx_eq_event_time ON earthquakes (event_time DESC);
CREATE INDEX IF NOT EXISTS idx_eq_time_mag ON earthquakes (event_time, magnitude);
"""

UPSERT = """
INSERT INTO earthquakes
    (id, magnitude, place, event_time, updated_at, longitude, latitude, depth, tsunami, felt, url)
VALUES
    (:id, :magnitude, :place, :event_time, :updated_at, :longitude, :latitude, :depth, :tsunami, :felt, :url)
ON CONFLICT (id) DO UPDATE SET
    magnitude = EXCLUDED.magnitude,
    place = EXCLUDED.place,
    event_time = EXCLUDED.event_time,
    updated_at = EXCLUDED.updated_at,
    longitude = EXCLUDED.longitude,
    latitude = EXCLUDED.latitude,
    depth = EXCLUDED.depth,
    tsunami = EXCLUDED.tsunami,
    felt = EXCLUDED.felt,
    url = EXCLUDED.url,
    ingested_at = now();
"""


def _get_credentials():
    global _secret_cache
    if _secret_cache is None:
        resp = _sm.get_secret_value(SecretId=DB_SECRET_ARN)
        _secret_cache = json.loads(resp["SecretString"])
    return _secret_cache["username"], _secret_cache["password"]


def _connect():
    user, password = _get_credentials()
    ssl_ctx = ssl.create_default_context()
    ca = os.environ.get("DB_SSL_CA")
    if ca and os.path.exists(ca):
        # Prod hardening: verify the RDS server certificate against the CA bundle.
        ssl_ctx.load_verify_locations(ca)
    else:
        # Encryption in transit is still enforced (rds.force_ssl); peer
        # verification is disabled only when no CA bundle is provided.
        ssl_ctx.check_hostname = False
        ssl_ctx.verify_mode = ssl.CERT_NONE
    return pg8000.native.Connection(
        user=user,
        password=password,
        host=DB_HOST,
        port=DB_PORT,
        database=DB_NAME,
        ssl_context=ssl_ctx,
        timeout=15,
    )


def _fetch_geojson(url):
    req = urllib.request.Request(url, headers={"User-Agent": "earthquake-monitor/1.0"})
    with urllib.request.urlopen(req, timeout=HTTP_TIMEOUT) as resp:
        return json.load(resp)


def _epoch_ms_to_dt(value):
    if value is None:
        return None
    return dt.datetime.fromtimestamp(value / 1000.0, tz=dt.timezone.utc)


def _feature_to_row(feature):
    props = feature.get("properties", {})
    coords = (feature.get("geometry") or {}).get("coordinates") or [None, None, None]
    return {
        "id": feature.get("id"),
        "magnitude": props.get("mag"),
        "place": props.get("place"),
        "event_time": _epoch_ms_to_dt(props.get("time")),
        "updated_at": _epoch_ms_to_dt(props.get("updated")),
        "longitude": coords[0] if len(coords) > 0 else None,
        "latitude": coords[1] if len(coords) > 1 else None,
        "depth": coords[2] if len(coords) > 2 else None,
        "tsunami": props.get("tsunami", 0),
        "felt": props.get("felt"),
        "url": props.get("url"),
    }


def _upsert(conn, features):
    count = 0
    conn.run("BEGIN")
    try:
        for feature in features:
            row = _feature_to_row(feature)
            if not row["id"] or row["event_time"] is None:
                continue
            conn.run(UPSERT, **row)
            count += 1
        conn.run("COMMIT")
    except Exception:
        conn.run("ROLLBACK")
        raise
    return count


def _fetch_backfill(days):
    """Query the USGS API day-by-day to stay under the 20k result cap."""
    features = []
    today = dt.datetime.now(tz=dt.timezone.utc).date()
    for offset in range(days):
        day = today - dt.timedelta(days=offset)
        start = day.isoformat()
        end = (day + dt.timedelta(days=1)).isoformat()
        url = f"{QUERY_API}?format=geojson&starttime={start}&endtime={end}&orderby=time"
        try:
            data = _fetch_geojson(url)
            features.extend(data.get("features", []))
        except urllib.error.URLError as exc:
            print(f"backfill fetch failed for {start}: {exc}")
    return features


def _publish_freshness(conn, ingested):
    row = conn.run("SELECT max(event_time) AS latest FROM earthquakes")
    latest = row[0][0] if row and row[0] else None
    metrics = [{"MetricName": "IngestedCount", "Value": ingested, "Unit": "Count"}]
    if latest is not None:
        lag = (dt.datetime.now(tz=dt.timezone.utc) - latest).total_seconds()
        metrics.append(
            {"MetricName": "IngestionLagSeconds", "Value": max(lag, 0), "Unit": "Seconds"}
        )
    _cw.put_metric_data(Namespace=METRIC_NAMESPACE, MetricData=metrics)


def lambda_handler(event, _context):
    event = event or {}
    backfill_days = int(event.get("backfill_days", 0))
    conn = _connect()
    try:
        # Idempotent schema bootstrap.
        for stmt in filter(None, (s.strip() for s in SCHEMA.split(";"))):
            conn.run(stmt)

        try:
            if backfill_days > 0:
                features = _fetch_backfill(backfill_days)
            else:
                features = _fetch_geojson(USGS_FEED_URL).get("features", [])
        except urllib.error.URLError as exc:
            # Graceful degradation: the API keeps serving the last-known data
            # from RDS. Publish freshness (lag now grows) then fail so the DLQ
            # and error alarm fire.
            print(f"USGS fetch failed: {exc}")
            _publish_freshness(conn, 0)
            raise

        ingested = _upsert(conn, features)
        _publish_freshness(conn, ingested)
        result = {"ingested": ingested, "backfill_days": backfill_days}
        print(json.dumps(result))
        return result
    finally:
        conn.close()

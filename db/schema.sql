-- Earthquake Monitor - database schema
-- Owned/applied idempotently by the ingestion Lambda on every run.

CREATE TABLE IF NOT EXISTS earthquakes (
    id           TEXT PRIMARY KEY,          -- USGS event id
    magnitude    DOUBLE PRECISION,
    place        TEXT,
    event_time   TIMESTAMPTZ NOT NULL,      -- USGS properties.time (epoch ms)
    updated_at   TIMESTAMPTZ,               -- USGS properties.updated
    longitude    DOUBLE PRECISION,
    latitude     DOUBLE PRECISION,
    depth        DOUBLE PRECISION,          -- km
    tsunami      INTEGER DEFAULT 0,
    felt         INTEGER,
    url          TEXT,
    ingested_at  TIMESTAMPTZ NOT NULL DEFAULT now()
);

-- Supports "last 24h / 7d / 30d" range scans ordered by recency.
CREATE INDEX IF NOT EXISTS idx_eq_event_time ON earthquakes (event_time DESC);

-- Supports "top N by magnitude within a time window".
CREATE INDEX IF NOT EXISTS idx_eq_time_mag ON earthquakes (event_time, magnitude);

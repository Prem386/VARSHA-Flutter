-- Initial PostgreSQL + PostGIS schema for VARSHA community hazard reporting.
-- Covers: hazard reports, votes, status transition history, expiration, and
-- historical weather observations for future correlation analysis.

CREATE EXTENSION IF NOT EXISTS postgis;
CREATE EXTENSION IF NOT EXISTS pgcrypto;

CREATE TABLE IF NOT EXISTS hazard_reports (
    id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
    hazard_type TEXT NOT NULL CHECK (
        hazard_type IN (
            'waterlogging',
            'flooded_underpass',
            'submerged_road',
            'traffic_obstruction'
        )
    ),
    severity TEXT NOT NULL CHECK (severity IN ('low', 'medium', 'high')),
    status TEXT NOT NULL DEFAULT 'active' CHECK (
        status IN ('active', 'resolved', 'expired', 'dismissed')
    ),
    title TEXT,
    area TEXT,
    description TEXT,
    location GEOGRAPHY(Point, 4326) NOT NULL,
    reporter_fingerprint TEXT,
    upvotes INTEGER NOT NULL DEFAULT 0 CHECK (upvotes >= 0),
    downvotes INTEGER NOT NULL DEFAULT 0 CHECK (downvotes >= 0),
    source TEXT NOT NULL DEFAULT 'community',
    expires_at TIMESTAMPTZ,
    resolved_at TIMESTAMPTZ,
    created_at TIMESTAMPTZ NOT NULL DEFAULT NOW(),
    updated_at TIMESTAMPTZ NOT NULL DEFAULT NOW()
);

CREATE INDEX IF NOT EXISTS idx_hazard_reports_location
    ON hazard_reports USING GIST (location);

CREATE INDEX IF NOT EXISTS idx_hazard_reports_status_expires_at
    ON hazard_reports (status, expires_at);

CREATE INDEX IF NOT EXISTS idx_hazard_reports_created_at
    ON hazard_reports (created_at DESC);

CREATE INDEX IF NOT EXISTS idx_hazard_reports_type_status
    ON hazard_reports (hazard_type, status);

CREATE TABLE IF NOT EXISTS hazard_votes (
    id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
    report_id UUID NOT NULL REFERENCES hazard_reports(id) ON DELETE CASCADE,
    voter_fingerprint TEXT NOT NULL,
    vote SMALLINT NOT NULL CHECK (vote IN (-1, 1)),
    created_at TIMESTAMPTZ NOT NULL DEFAULT NOW(),
    updated_at TIMESTAMPTZ NOT NULL DEFAULT NOW(),
    UNIQUE (report_id, voter_fingerprint)
);

CREATE TABLE IF NOT EXISTS hazard_status_history (
    id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
    report_id UUID NOT NULL REFERENCES hazard_reports(id) ON DELETE CASCADE,
    from_status TEXT CHECK (
        from_status IS NULL
        OR from_status IN ('active', 'resolved', 'expired', 'dismissed')
    ),
    to_status TEXT NOT NULL CHECK (
        to_status IN ('active', 'resolved', 'expired', 'dismissed')
    ),
    reason TEXT,
    changed_at TIMESTAMPTZ NOT NULL DEFAULT NOW()
);

CREATE INDEX IF NOT EXISTS idx_hazard_status_history_report_changed
    ON hazard_status_history (report_id, changed_at DESC);

CREATE TABLE IF NOT EXISTS weather_observations (
    id BIGSERIAL PRIMARY KEY,
    cell_id TEXT NOT NULL,
    observed_at TIMESTAMPTZ NOT NULL,
    precipitation_mm DOUBLE PRECISION,
    rain_mm DOUBLE PRECISION,
    precipitation_probability DOUBLE PRECISION,
    source TEXT NOT NULL DEFAULT 'open_meteo',
    payload JSONB,
    created_at TIMESTAMPTZ NOT NULL DEFAULT NOW(),
    UNIQUE (cell_id, observed_at, source)
);

CREATE INDEX IF NOT EXISTS idx_weather_observations_cell_time
    ON weather_observations (cell_id, observed_at DESC);

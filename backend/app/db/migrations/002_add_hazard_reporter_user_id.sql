-- Add authenticated Supabase Auth reporter identity to hazard_reports.
-- Nullable to preserve existing rows created before auth integration.

ALTER TABLE hazard_reports
    ADD COLUMN IF NOT EXISTS reporter_user_id UUID;

CREATE INDEX IF NOT EXISTS idx_hazard_reports_reporter_user_id
    ON hazard_reports (reporter_user_id)
    WHERE reporter_user_id IS NOT NULL;

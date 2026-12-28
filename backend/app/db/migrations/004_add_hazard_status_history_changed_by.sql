-- Add authenticated actor UUID to hazard_status_history.
-- Nullable to preserve existing history rows and avoid coupling to auth.users.

ALTER TABLE hazard_status_history
    ADD COLUMN IF NOT EXISTS changed_by UUID;

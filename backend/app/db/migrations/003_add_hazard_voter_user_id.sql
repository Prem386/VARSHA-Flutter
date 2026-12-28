-- Add authenticated Supabase Auth voter identity to hazard_votes.
-- Preserves existing voter_fingerprint column and rows for backwards compatibility.

ALTER TABLE hazard_votes
    ADD COLUMN IF NOT EXISTS voter_user_id UUID,
    ALTER COLUMN voter_fingerprint DROP NOT NULL;

DO $$
BEGIN
    IF NOT EXISTS (
        SELECT 1
        FROM pg_constraint
        WHERE conname = 'chk_hazard_votes_voter_identity'
    ) THEN
        ALTER TABLE hazard_votes
            ADD CONSTRAINT chk_hazard_votes_voter_identity
            CHECK (voter_user_id IS NOT NULL OR voter_fingerprint IS NOT NULL);
    END IF;
END $$;

CREATE UNIQUE INDEX IF NOT EXISTS idx_hazard_votes_report_voter_user
    ON hazard_votes (report_id, voter_user_id)
    WHERE voter_user_id IS NOT NULL;

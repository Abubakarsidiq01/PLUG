ALTER TABLE job_ratings ADD COLUMN risk_signal TEXT
    CHECK (risk_signal IN ('reciprocal','rating_loop','repeat_customer','rapid_ratings'));
CREATE INDEX job_ratings_recent ON job_ratings(submitted_at, request_id);
CREATE INDEX rating_pending_risk ON job_ratings(request_id) WHERE risk_signal IS NOT NULL AND status='submitted';

-- Written only by trusted verification integrations. No provider-supplied attestation.
CREATE TABLE reputation_evidence (
    provider_id TEXT PRIMARY KEY REFERENCES provider_profiles(user_id) ON DELETE CASCADE,
    document_verified_at TIMESTAMPTZ,
    document_expires_at TIMESTAMPTZ,
    last_incident_at TIMESTAMPTZ,
    CHECK (document_expires_at IS NULL OR document_expires_at > document_verified_at)
);

CREATE TABLE reputation_history (
    id BIGSERIAL PRIMARY KEY,
    provider_id TEXT NOT NULL,
    profile JSONB NOT NULL,
    eligible_since TIMESTAMPTZ,
    frozen BOOLEAN NOT NULL,
    cause TEXT NOT NULL,
    badge_event TEXT CHECK (badge_event IN ('granted','removed')),
    recorded_at TIMESTAMPTZ NOT NULL
);
CREATE INDEX reputation_history_latest ON reputation_history(provider_id,id DESC);
CREATE RULE reputation_history_no_update AS ON UPDATE TO reputation_history DO INSTEAD NOTHING;
CREATE RULE reputation_history_no_delete AS ON DELETE TO reputation_history DO INSTEAD NOTHING;

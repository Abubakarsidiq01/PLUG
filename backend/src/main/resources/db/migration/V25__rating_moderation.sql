ALTER TABLE job_ratings
    ADD COLUMN case_id TEXT NOT NULL UNIQUE DEFAULT ('case_' || gen_random_uuid()),
    ADD COLUMN revision INTEGER NOT NULL DEFAULT 1 CHECK (revision > 0),
    ADD COLUMN dispute_reason TEXT CHECK (char_length(dispute_reason) BETWEEN 1 AND 500),
    ADD COLUMN disputed_at TIMESTAMPTZ,
    ADD CONSTRAINT rating_dispute_pair CHECK ((disputed_at IS NULL) = (dispute_reason IS NULL)),
    ADD CONSTRAINT held_requires_dispute CHECK (status <> 'held' OR disputed_at IS NOT NULL);

CREATE TABLE rating_decisions (
    event_id TEXT PRIMARY KEY,
    case_id TEXT NOT NULL,
    revision INTEGER NOT NULL,
    actor_id TEXT NOT NULL,
    reason TEXT NOT NULL CHECK (char_length(reason) BETWEEN 1 AND 500),
    previous_status TEXT NOT NULL,
    next_status TEXT NOT NULL,
    decided_at TIMESTAMPTZ NOT NULL,
    UNIQUE (case_id, revision)
);

CREATE TABLE rating_challenges (
    actor_id TEXT PRIMARY KEY REFERENCES users(id) ON DELETE CASCADE,
    binding TEXT NOT NULL,
    token_hash TEXT NOT NULL,
    issued_at TIMESTAMPTZ NOT NULL
);
CREATE INDEX rating_queue ON job_ratings(submitted_at,id) WHERE status IN ('submitted','held');

-- Decisions remain independent of account and request deletion, like audit_events.
CREATE RULE rating_decisions_no_update AS ON UPDATE TO rating_decisions DO INSTEAD NOTHING;
CREATE RULE rating_decisions_no_delete AS ON DELETE TO rating_decisions DO INSTEAD NOTHING;

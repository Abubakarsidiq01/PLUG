-- V20: Hourly-cap skips recorded during wave matching so GET /v1/admin/requests/{id}/matches
-- reports outcome='capped' without counting skipped candidates against the cap of 14.
CREATE TABLE request_match_skips (
    skip_id TEXT PRIMARY KEY DEFAULT 'skp_' || gen_random_uuid(),
    request_id TEXT NOT NULL REFERENCES requests(id) ON DELETE CASCADE,
    channel TEXT NOT NULL CHECK (channel IN ('app', 'sms')),
    recipient_id TEXT NOT NULL CHECK (recipient_id ~ '^(sup|usr)_[A-Za-z0-9-]+$' AND length(recipient_id) <= 64),
    wave SMALLINT NOT NULL CHECK (wave BETWEEN 1 AND 3),
    distance_m INTEGER NOT NULL CHECK (distance_m BETWEEN 0 AND 80000),
    rank_score NUMERIC(5, 2) NOT NULL,
    reason TEXT NOT NULL CHECK (reason IN ('capped', 'suppressed')),
    skipped_at TIMESTAMPTZ NOT NULL DEFAULT now()
);
CREATE UNIQUE INDEX request_match_skips_req_recipient_idx ON request_match_skips(request_id, recipient_id);
CREATE INDEX request_match_skips_req_idx ON request_match_skips(request_id, wave, skipped_at);

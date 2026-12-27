-- Phase A/B hardening & booking coordination (V39).
-- 1. Staff-verified provider licences: licence_ref alone no longer unlocks regulated matching.
ALTER TABLE provider_profiles
    ADD COLUMN licence_verified_at TIMESTAMPTZ,
    ADD COLUMN licence_verified_by TEXT REFERENCES users(id);

-- 2. Duration-aware slot overlap prevention on portal offers.
ALTER TABLE request_offers
    ADD COLUMN estimated_duration_m INTEGER NOT NULL DEFAULT 60
        CHECK (estimated_duration_m BETWEEN 15 AND 480);

-- 3. Scout impossible-travel / teleportation guard.
ALTER TABLE scout_preferences
    ADD COLUMN last_latitude DOUBLE PRECISION,
    ADD COLUMN last_longitude DOUBLE PRECISION,
    ADD COLUMN last_location_at TIMESTAMPTZ;

-- 4. Outcome no-show penalty tracking + score_history cause extension.
ALTER TABLE request_reservations
    ADD COLUMN no_show_penalized BOOLEAN NOT NULL DEFAULT FALSE;

ALTER TABLE score_history
    DROP CONSTRAINT score_history_cause_check,
    ADD CONSTRAINT score_history_cause_check CHECK (cause IN (
        'job_completed', 'reservation_confirmed', 'reservation_released',
        'reservation_timed_out', 'reservation_canceled', 'offer_sent',
        'match_declined', 'silence_detected', 'standing_changed', 'no_show_detected'
    ));

-- 5. Confirmed-booking coordination thread (active only while request status = 'confirmed').
CREATE TABLE booking_messages (
    id TEXT PRIMARY KEY CHECK (id ~ '^msg_[A-Za-z0-9-]+$'),
    request_id TEXT NOT NULL REFERENCES requests(id) ON DELETE CASCADE,
    sender_id TEXT NOT NULL REFERENCES users(id) ON DELETE CASCADE,
    sender_role TEXT NOT NULL CHECK (sender_role IN ('customer', 'provider')),
    kind TEXT NOT NULL CHECK (kind IN ('text', 'arrival_status', 'address_share')),
    body TEXT NOT NULL CHECK (char_length(body) BETWEEN 1 AND 500),
    created_at TIMESTAMPTZ NOT NULL DEFAULT now()
);
CREATE INDEX booking_messages_request_idx ON booking_messages(request_id, created_at, id);

-- 6. Customer post-confirm late-cancel tracking for abuse cooldowns.
CREATE TABLE customer_cancellations (
    id BIGSERIAL PRIMARY KEY,
    user_id TEXT NOT NULL REFERENCES users(id) ON DELETE CASCADE,
    request_id TEXT NOT NULL REFERENCES requests(id) ON DELETE CASCADE,
    canceled_at TIMESTAMPTZ NOT NULL DEFAULT now(),
    UNIQUE (request_id)
);
CREATE INDEX customer_cancellations_user_idx ON customer_cancellations(user_id, canceled_at DESC);

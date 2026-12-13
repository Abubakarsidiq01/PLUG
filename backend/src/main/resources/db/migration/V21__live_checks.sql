-- Explicit allowlist. Existing supplier seeds are never automatically eligible.
CREATE TABLE live_places (
    place_id text PRIMARY KEY REFERENCES places(id),
    approved boolean NOT NULL DEFAULT false
);
CREATE TABLE scout_preferences (
    user_id text PRIMARY KEY REFERENCES users(id),
    enabled boolean NOT NULL,
    initials text CHECK (initials ~ '^[A-Z]{1,3}$'),
    CHECK (NOT enabled OR initials IS NOT NULL)
);
CREATE TABLE scout_presence (
    user_id text REFERENCES scout_preferences(user_id),
    place_id text REFERENCES live_places(place_id),
    expires_at timestamptz NOT NULL,
    PRIMARY KEY(user_id,place_id)
);
CREATE INDEX scout_near ON scout_presence(place_id,expires_at);
CREATE TABLE live_blocks (
    blocker text REFERENCES users(id),
    blocked text REFERENCES users(id),
    PRIMARY KEY(blocker,blocked)
);
CREATE TABLE live_checks (
    id text PRIMARY KEY,
    requester text NOT NULL REFERENCES users(id),
    place_id text NOT NULL REFERENCES live_places(place_id),
    topic text NOT NULL CHECK (topic IN ('busy','line','parking','open')),
    started_at timestamptz NOT NULL,
    expires_at timestamptz NOT NULL,
    stopped boolean NOT NULL DEFAULT false
);
CREATE INDEX live_quota ON live_checks(requester,started_at DESC);
CREATE TABLE scout_tasks (
    id text PRIMARY KEY,
    check_id text NOT NULL REFERENCES live_checks(id),
    scout text NOT NULL REFERENCES users(id),
    invited_at timestamptz NOT NULL,
    opened boolean NOT NULL DEFAULT false,
    canceled boolean NOT NULL DEFAULT false,
    reply text,
    initials text,
    answered_at timestamptz,
    UNIQUE(check_id,scout),
    CHECK ((reply IS NULL) = (answered_at IS NULL))
);
CREATE INDEX scout_inbox ON scout_tasks(scout,invited_at DESC);
CREATE TABLE scout_credits (
    task_id text PRIMARY KEY REFERENCES scout_tasks(id),
    earned_at timestamptz NOT NULL
);
CREATE FUNCTION reject_credit_edit() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
    RAISE EXCEPTION 'Scout credits are append-only';
END;
$$;
CREATE TRIGGER immutable_credit BEFORE UPDATE OR DELETE ON scout_credits
FOR EACH ROW EXECUTE FUNCTION reject_credit_edit();
CREATE TABLE live_events (
    id bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    resource_id text NOT NULL,
    outcome text NOT NULL,
    request_id text NOT NULL,
    recorded_at timestamptz NOT NULL
);

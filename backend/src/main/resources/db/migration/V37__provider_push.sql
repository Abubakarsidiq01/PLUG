-- The token follows a login chain across access-token rotation, never across sign-out.
CREATE TABLE provider_push_devices (
    id text PRIMARY KEY,
    environment text NOT NULL CHECK (environment IN ('sandbox','production')),
    token_hash text NOT NULL,
    sealed_token bytea NOT NULL,
    user_id text NOT NULL REFERENCES users(id) ON DELETE CASCADE,
    chain_id text NOT NULL,
    registered_at timestamptz NOT NULL DEFAULT now(),
    UNIQUE (environment, token_hash),
    UNIQUE (environment, user_id, chain_id)
);

CREATE FUNCTION forget_provider_device() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
    DELETE FROM provider_push_devices WHERE user_id=NEW.user_id AND chain_id=NEW.chain_id;
    RETURN NEW;
END
$$;
CREATE TRIGGER forget_provider_device AFTER UPDATE OF revoked_at ON sessions
    FOR EACH ROW WHEN (NEW.revoked_at IS NOT NULL AND NEW.revoked_reason <> 'rotated')
    EXECUTE FUNCTION forget_provider_device();

-- Committed pending reservations are the durable source. A per-device claim precedes I/O.
CREATE TABLE provider_selection_push (
    reservation_id text REFERENCES request_reservations(id) ON DELETE CASCADE,
    device_id text REFERENCES provider_push_devices(id) ON DELETE CASCADE,
    claimed_at timestamptz NOT NULL DEFAULT now(),
    outcome text NOT NULL DEFAULT 'unknown' CHECK (outcome IN ('unknown','accepted','rejected')),
    PRIMARY KEY (reservation_id, device_id)
);
CREATE INDEX provider_selection_push_recent ON provider_selection_push(device_id, claimed_at DESC);
CREATE INDEX provider_push_pending ON request_reservations(confirm_by,provider_id) WHERE status='pending';

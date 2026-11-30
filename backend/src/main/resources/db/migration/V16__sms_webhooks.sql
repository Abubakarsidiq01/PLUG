-- P3.S3 Twilio webhooks and the SMS gateway (contract 0.7.7 twilioInbound, twilioStatusCallback). Expand only.

-- PLUG queues the replies cases.v1 gives reply_by plug. Bare template ids, as in P3.S2.
ALTER TABLE sms_outbox DROP CONSTRAINT sms_outbox_template_check;
ALTER TABLE sms_outbox ADD CONSTRAINT sms_outbox_template_check
    CHECK (template IN ('optin_confirm','stop_confirm','pause_confirm','help'));
-- Status callbacks find a row by Twilio's sid; statuses only move forward.
ALTER TABLE sms_outbox ADD COLUMN provider_sid TEXT UNIQUE CHECK (provider_sid ~ '^(SM|MM)[0-9a-f]{32}$');
ALTER TABLE sms_outbox ADD COLUMN error_code TEXT CHECK (char_length(error_code) <= 10);
ALTER TABLE sms_outbox ADD COLUMN updated_at TIMESTAMPTZ;

-- The suppression list is the authority at send time, for any number, supplier or not.
-- Keyed by the supplier-phone HMAC (SupplierPhones.hash); the number is never stored.
CREATE TABLE sms_suppressions (
    phone_hash TEXT PRIMARY KEY,
    -- Surrogate key for the admin list cursor, so no cursor carries the phone hash.
    id BIGSERIAL NOT NULL UNIQUE,
    supplier_id TEXT REFERENCES suppliers(id),
    state TEXT NOT NULL CHECK (state IN ('revoked','paused')),
    source TEXT NOT NULL CHECK (source IN ('sms_keyword','carrier')),
    since TIMESTAMPTZ NOT NULL,
    paused_until TIMESTAMPTZ,
    phone_last2 TEXT NOT NULL CHECK (phone_last2 ~ '^[0-9]{2}$'),
    CHECK ((state = 'paused') = (paused_until IS NOT NULL))
);
CREATE INDEX sms_suppressions_since_idx ON sms_suppressions(since DESC, id DESC);

-- Replay protection: a MessageSid is claimed for 7 days.
CREATE TABLE sms_message_claims (
    message_sid TEXT PRIMARY KEY CHECK (message_sid ~ '^(SM|MM)[0-9a-f]{32}$'),
    claimed_at TIMESTAMPTZ NOT NULL
);
CREATE INDEX sms_message_claims_retention_idx ON sms_message_claims(claimed_at);

-- One row per processed inbound text: the parse result only, never the body or the number.
-- No foreign key: the log outlives what it describes.
CREATE TABLE sms_inbound_log (
    id TEXT PRIMARY KEY CHECK (id ~ '^msg_[A-Za-z0-9-]+$' AND length(id) <= 64),
    supplier_id TEXT CHECK (supplier_id ~ '^sup_[A-Za-z0-9-]+$'),
    parse_result TEXT NOT NULL CHECK (parse_result IN ('offer','decline','confirm','release','stop','start','pause','help',
        'incomplete','over_budget','outside_window','unparseable','no_open_context','duplicate')),
    created_at TIMESTAMPTZ NOT NULL
);
CREATE INDEX sms_inbound_log_created_idx ON sms_inbound_log(created_at DESC);

-- delivery=simulator: what would have been sent, by phone hash only, never the number or the body.
CREATE TABLE sms_simulator_outbox (
    sid TEXT PRIMARY KEY CHECK (sid ~ '^SM[0-9a-f]{32}$'),
    phone_hash TEXT NOT NULL,
    created_at TIMESTAMPTZ NOT NULL
);

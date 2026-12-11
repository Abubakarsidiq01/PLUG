-- P3.S9 outbound SMS worker and the admin message log (contract 0.7.7 listMessages). Expand only.

-- Every SMS template in contracts/messages/templates.v1.json. Bare ids, as in P3.S2 and P3.S3.
ALTER TABLE sms_outbox DROP CONSTRAINT sms_outbox_template_check;
ALTER TABLE sms_outbox ADD CONSTRAINT sms_outbox_template_check
    CHECK (template IN ('optin_confirm','optin_confirmed','outreach','offer_received','offer_incomplete','offer_over_budget',
        'offer_outside_window','unparseable','request_closed','reservation_request','booked','released','reservation_timed_out',
        'reservation_canceled','help','stop_confirm','pause_confirm'));
-- No foreign key: the message log outlives what it describes.
ALTER TABLE sms_outbox ADD COLUMN request_id TEXT CHECK (request_id ~ '^req_[A-Za-z0-9-]+$' AND length(request_id) <= 64);
-- Template placeholders only. Never a phone number: the worker decrypts that in memory at send time.
ALTER TABLE sms_outbox ADD COLUMN params JSONB NOT NULL DEFAULT '{}'::jsonb CHECK (jsonb_typeof(params) = 'object');
ALTER TABLE sms_outbox ADD COLUMN attempts INTEGER NOT NULL DEFAULT 0 CHECK (attempts >= 0);
-- A row is due when status = 'queued' and next_attempt_at <= now().
ALTER TABLE sms_outbox ADD COLUMN next_attempt_at TIMESTAMPTZ NOT NULL DEFAULT now();
-- Set while one worker holds the row; a row whose lease ran out mid-send is never sent again.
ALTER TABLE sms_outbox ADD COLUMN lease_until TIMESTAMPTZ;
-- A fixed description of the failure, never provider text, a number or a body.
ALTER TABLE sms_outbox ADD COLUMN last_error TEXT CHECK (char_length(last_error) <= 200);
ALTER TABLE sms_outbox ADD COLUMN dead_lettered_at TIMESTAMPTZ;
CREATE INDEX sms_outbox_due_idx ON sms_outbox(next_attempt_at, id) WHERE status = 'queued';

-- No foreign keys, as for the rest of the inbound log.
ALTER TABLE sms_inbound_log ADD COLUMN request_id TEXT CHECK (request_id ~ '^req_[A-Za-z0-9-]+$' AND length(request_id) <= 64);
ALTER TABLE sms_inbound_log ADD COLUMN offer_id TEXT CHECK (offer_id ~ '^off_[A-Za-z0-9-]+$' AND length(offer_id) <= 64);

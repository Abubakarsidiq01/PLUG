CREATE TABLE account_settings (
    user_id text REFERENCES users(id) ON DELETE CASCADE,
    kind text CHECK (kind IN ('notifications','privacy')),
    revision integer NOT NULL CHECK (revision > 0),
    choices jsonb NOT NULL CHECK (jsonb_typeof(choices)='object'),
    PRIMARY KEY(user_id,kind)
);

-- Keep revisions after unblock. The existing live_blocks relation remains the source of truth.
CREATE TABLE block_revisions (
    actor text REFERENCES users(id) ON DELETE CASCADE,
    counterpart text REFERENCES users(id) ON DELETE CASCADE,
    revision integer NOT NULL CHECK (revision > 0),
    PRIMARY KEY(actor,counterpart),
    CHECK (actor<>counterpart)
);
ALTER TABLE request_matches ADD COLUMN safety_closed boolean NOT NULL DEFAULT false;

CREATE TABLE safety_reports (
    id text PRIMARY KEY,
    reporter text NOT NULL REFERENCES users(id) ON DELETE CASCADE,
    subject text NOT NULL CHECK (subject IN ('interaction','profile','review','scout_task')),
    reference_id text NOT NULL,
    category text NOT NULL CHECK (category IN ('unsafe','harassment','fraud','privacy','other')),
    detail text CHECK (char_length(detail) BETWEEN 1 AND 500),
    submitted_at timestamptz NOT NULL DEFAULT now()
);
CREATE INDEX safety_report_time ON safety_reports(submitted_at,id);
ALTER TABLE audit_events ADD COLUMN previous_state jsonb, ADD COLUMN resulting_state jsonb;

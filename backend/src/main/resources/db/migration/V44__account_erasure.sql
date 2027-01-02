-- Account deletion, part 2: history is locked at deletion and erased 30 days later.
-- Only identity/AccountEraser reads or writes locked_history. The 30 days and the 12 months live there.
-- Give up instead of queueing every sign-in behind a table lock. The migration can run again.
SET LOCAL lock_timeout = '5s';
ALTER TABLE users ADD COLUMN erase_after timestamptz, ADD COLUMN erased_at timestamptz,
    ADD COLUMN erase_checked_at timestamptz;
CREATE INDEX users_waiting_for_erasure ON users(erase_after) WHERE status = 'deleted' AND erased_at IS NULL;

CREATE TABLE locked_history (
    id bigserial PRIMARY KEY,
    user_id text NOT NULL REFERENCES users(id) ON DELETE CASCADE,
    source text NOT NULL,
    request_id text,
    payload jsonb NOT NULL,
    locked_at timestamptz NOT NULL DEFAULT now()
);
CREATE INDEX locked_history_by_user ON locked_history(user_id);

-- A legal request to keep an account's records. Placed and released by hand: docs/runbooks/legal-requests.md.
CREATE TABLE account_holds (
    id bigserial PRIMARY KEY,
    user_id text NOT NULL REFERENCES users(id),
    reference text NOT NULL CHECK (char_length(reference) BETWEEN 1 AND 120),
    placed_by text NOT NULL CHECK (char_length(placed_by) BETWEEN 1 AND 120),
    placed_at timestamptz NOT NULL DEFAULT now(),
    review_at timestamptz NOT NULL DEFAULT now() + interval '90 days',
    released_at timestamptz,
    released_by text,
    CHECK ((released_at IS NULL) = (released_by IS NULL))
);
CREATE INDEX account_holds_by_user ON account_holds(user_id);

-- The keyed sign-in hash of a suspended or seriously reported account. No expiry while a report is undecided.
CREATE TABLE retained_sign_ins (
    provider text NOT NULL,
    subject_hash text NOT NULL,
    user_id text NOT NULL REFERENCES users(id) ON DELETE CASCADE,
    created_at timestamptz NOT NULL DEFAULT now(),
    expires_at timestamptz,
    PRIMARY KEY (provider, subject_hash, user_id)
);

-- A new account under the sign-in of a deleted, suspended one. Its owner reinstates both together.
CREATE VIEW returned_suspended AS
    SELECT i.user_id, k.user_id AS earlier FROM identities i
      JOIN retained_sign_ins k ON k.provider = i.provider AND k.subject_hash = i.subject_hash AND k.user_id <> i.user_id
      JOIN provider_profiles p ON p.user_id = k.user_id AND p.standing = 'suspended'
     WHERE k.expires_at > now();
CREATE VIEW suspended_people AS
    SELECT user_id FROM provider_profiles WHERE standing = 'suspended'
    UNION SELECT user_id FROM returned_suspended;

-- Who a report is about. The reference alone cannot say so once the account is erased.
ALTER TABLE safety_reports ADD COLUMN subject_user text REFERENCES users(id) ON DELETE CASCADE;
CREATE INDEX safety_reports_by_subject_user ON safety_reports(subject_user);
CREATE INDEX safety_reports_by_reference ON safety_reports(reference_id);
UPDATE safety_reports s SET subject_user = o.provider_id FROM request_offers o
    WHERE o.id = s.reference_id AND o.provider_id <> s.reporter;
UPDATE safety_reports s SET subject_user = CASE WHEN m.provider_id = s.reporter THEN r.user_id ELSE m.provider_id END
    FROM request_matches m JOIN requests r ON r.id = m.request_id WHERE m.match_id = s.reference_id;
UPDATE safety_reports s SET subject_user = r.user_id FROM job_ratings j JOIN requests r ON r.id = j.request_id
    WHERE j.id = s.reference_id;
UPDATE safety_reports s SET subject_user = c.requester FROM scout_tasks t JOIN live_checks c ON c.id = t.check_id
    WHERE t.id = s.reference_id;

ALTER TABLE request_constraints ALTER COLUMN latitude DROP NOT NULL, ALTER COLUMN longitude DROP NOT NULL;
ALTER TABLE live_checks ALTER COLUMN requester DROP NOT NULL;
ALTER TABLE scout_tasks ALTER COLUMN scout DROP NOT NULL;

-- Score history stays append-only for everyone except a deleted account. A refused delete still changes nothing.
DROP RULE reputation_history_no_delete ON reputation_history;
CREATE FUNCTION keep_reputation_history() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
    IF EXISTS (SELECT 1 FROM users WHERE id = OLD.provider_id AND status = 'deleted') THEN RETURN OLD; END IF;
    RETURN NULL;
END
$$;
CREATE TRIGGER reputation_history_no_delete BEFORE DELETE ON reputation_history
    FOR EACH ROW EXECUTE FUNCTION keep_reputation_history();

-- Accounts whose records must not be erased. A release takes effect seven days later.
CREATE VIEW held_accounts AS
    SELECT DISTINCT user_id FROM account_holds
     WHERE released_at IS NULL OR released_at > now() - interval '7 days';

-- Reports that still protect their records: undecided, decided within 30 days, or missing the decision time.
CREATE VIEW open_cases AS
    SELECT s.id, s.reference_id, s.reporter, s.subject_user FROM safety_reports s
     WHERE s.status IN ('received', 'reviewing') OR COALESCE((
        SELECT max(a.occurred_at) FROM audit_events a WHERE a.action = 'report_resolved'
           AND a.resource = 'safety_report' AND a.resource_id = s.id), 'infinity') > now() - interval '30 days';

-- Requests and live checks the eraser must leave alone.
CREATE VIEW kept_requests AS
    SELECT id AS request_id FROM requests WHERE user_id IN (SELECT user_id FROM held_accounts)
    UNION SELECT request_id FROM request_reservations WHERE provider_id IN (SELECT user_id FROM held_accounts)
    UNION SELECT request_id FROM request_offers WHERE provider_id IN (SELECT user_id FROM held_accounts)
    UNION SELECT a.request_id FROM neighbor_asks a JOIN neighbor_replies n ON n.ask_id = a.id
           WHERE a.helper_id IN (SELECT user_id FROM held_accounts)
    UNION SELECT o.request_id FROM request_offers o JOIN open_cases c ON c.reference_id = o.id
    UNION SELECT m.request_id FROM request_matches m JOIN open_cases c ON c.reference_id = m.match_id
    UNION SELECT j.request_id FROM job_ratings j JOIN open_cases c ON c.reference_id = j.id;

CREATE VIEW kept_checks AS
    SELECT id AS check_id FROM live_checks WHERE requester IN (SELECT user_id FROM held_accounts)
    UNION SELECT check_id FROM scout_tasks WHERE scout IN (SELECT user_id FROM held_accounts)
    UNION SELECT t.check_id FROM scout_tasks t JOIN open_cases c ON c.reference_id = t.id;

CREATE OR REPLACE VIEW retention_review AS
    SELECT 'history'::text AS category, id AS reference_id, deleted_at AS started_at, erase_after AS due_at
      FROM users WHERE status = 'deleted' AND erased_at IS NULL
    UNION ALL
    SELECT 'closed_case', r.id, decision.closed_at, decision.closed_at + interval '720 hours'
      FROM safety_reports r LEFT JOIN LATERAL (
          SELECT max(a.occurred_at) AS closed_at FROM audit_events a
           WHERE a.action = 'report_resolved' AND a.resource = 'safety_report' AND a.resource_id = r.id
      ) decision ON true
     WHERE r.status IN ('substantiated', 'dismissed')
    UNION ALL
    SELECT 'open_case', id, submitted_at, submitted_at + interval '720 hours'
      FROM safety_reports WHERE status IN ('received', 'reviewing');

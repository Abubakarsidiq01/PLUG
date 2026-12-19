-- Checking a waiting request must not change its public timestamp or revision.
ALTER TABLE requests ADD COLUMN worker_checked_at timestamptz;
CREATE INDEX requests_worker_rotation_idx ON requests (greatest(updated_at, worker_checked_at), id)
    WHERE status IN ('submitted','routed','awaiting_responses','draft','ranked','user_selected','confirmed');

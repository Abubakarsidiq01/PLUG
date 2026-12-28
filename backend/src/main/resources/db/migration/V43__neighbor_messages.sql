-- Neighbor help step 5 (contract 0.15.0): messages between the asker and the helper of an
-- accepted reply. No sender user id: the role and the reply identify the sender, and rows go
-- with the ask (30-day purge, account deletion) through the reply cascade.
CREATE TABLE neighbor_messages (
    id text PRIMARY KEY CHECK (id ~ '^nmg_[A-Za-z0-9-]+$'),
    reply_id text NOT NULL REFERENCES neighbor_replies(id) ON DELETE CASCADE,
    sender_role text NOT NULL CHECK (sender_role IN ('asker', 'helper')),
    body text NOT NULL CHECK (char_length(body) BETWEEN 1 AND 500),
    created_at timestamptz NOT NULL
);
CREATE INDEX neighbor_messages_thread ON neighbor_messages(reply_id, created_at, id);

-- Either party closing the thread is permanent; nothing clears it.
ALTER TABLE neighbor_replies ADD COLUMN closed_at timestamptz;

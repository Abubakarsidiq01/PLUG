-- Match the two staff keyset pagination orders, including timestamp ties.
CREATE INDEX provider_active_page_idx ON provider_profiles (created_at DESC, user_id DESC)
    WHERE retired_at IS NULL;
CREATE INDEX asks_page_idx ON asks (created_at DESC, id DESC);

-- Trend reports join just one place and topic to the responding scouts.
CREATE INDEX live_checks_place_topic_idx ON live_checks (place_id, topic, id);

-- Matching checks blocks in both directions. The primary key covers blocker first.
CREATE INDEX live_blocks_reverse_idx ON live_blocks (blocked, blocker);

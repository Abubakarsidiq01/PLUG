-- Neighbor help opt-in: adult_confirmed_at IS NOT NULL means opted in. area is a coarse (2 decimal) point,
-- cleared by the 14-day purge (opt-in stays) and by opt-out (which also clears adult_confirmed_at).
CREATE TABLE neighbor_preferences (
    user_id text PRIMARY KEY REFERENCES users(id) ON DELETE CASCADE,
    adult_confirmed_at timestamptz,
    area geography(Point,4326),
    area_updated_at timestamptz,
    -- Coordinate-free; kept after opt-out so off then on cannot dodge the 24h area-change limit.
    last_area_change_at timestamptz,
    CHECK ((area IS NULL) = (area_updated_at IS NULL))
);
CREATE INDEX neighbor_preferences_stale ON neighbor_preferences(area_updated_at) WHERE area IS NOT NULL;

-- Keep availability independent of how many approved places matched.
ALTER TABLE scout_preferences ADD COLUMN available_until timestamptz;
UPDATE scout_preferences SET enabled=false, initials=NULL WHERE enabled;
ALTER TABLE scout_preferences ADD CONSTRAINT scout_availability_matches_opt_in
    CHECK (enabled = (available_until IS NOT NULL));
CREATE INDEX scout_expiration ON scout_preferences(available_until) WHERE enabled;

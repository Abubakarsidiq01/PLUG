-- Keep the profile key for score and booking history without keeping the service address.
ALTER TABLE provider_profiles
    ADD COLUMN retired_at timestamptz,
    ALTER COLUMN base_location DROP NOT NULL,
    ALTER COLUMN location_precision DROP NOT NULL,
    ALTER COLUMN time_zone DROP NOT NULL,
    ALTER COLUMN travel_radius_m DROP NOT NULL,
    ADD CONSTRAINT retired_provider_details CHECK (
        (retired_at IS NULL AND base_location IS NOT NULL AND location_precision IS NOT NULL
         AND time_zone IS NOT NULL AND travel_radius_m IS NOT NULL)
        OR
        (retired_at IS NOT NULL AND NOT accepting AND base_location IS NULL AND location_precision IS NULL
         AND time_zone IS NULL AND travel_radius_m IS NULL AND licence_ref IS NULL AND business='{}'::jsonb)
    );

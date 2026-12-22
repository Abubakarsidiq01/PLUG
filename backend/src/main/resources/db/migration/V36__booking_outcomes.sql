-- Enroll at selection. Existing reservations keep their original completion policy.
ALTER TABLE request_reservations
    ADD COLUMN outcome_required boolean NOT NULL DEFAULT false,
    ADD COLUMN customer_outcome text CHECK (customer_outcome IN ('completed','working','no_show','problem')),
    ADD COLUMN provider_outcome text CHECK (provider_outcome IN ('completed','working','no_show','problem')),
    ADD COLUMN customer_outcome_at timestamptz,
    ADD COLUMN provider_outcome_at timestamptz,
    ADD CONSTRAINT reservation_outcome_times CHECK (
        (customer_outcome IS NULL) = (customer_outcome_at IS NULL)
        AND (provider_outcome IS NULL) = (provider_outcome_at IS NULL)
        AND (outcome_required OR (customer_outcome IS NULL AND provider_outcome IS NULL))
    );

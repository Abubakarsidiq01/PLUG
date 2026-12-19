-- Recoveries compare the version observed by the owner with the locked request.
ALTER TABLE requests ADD COLUMN revision integer NOT NULL DEFAULT 1 CHECK (revision > 0);

ALTER TABLE safety_reports
    ADD COLUMN status text NOT NULL DEFAULT 'received'
        CHECK (status IN ('received','reviewing','substantiated','dismissed')),
    ADD COLUMN revision integer NOT NULL DEFAULT 1 CHECK (revision > 0);
CREATE INDEX unresolved_reports ON safety_reports(submitted_at,id)
    WHERE status IN ('received','reviewing');

-- A decision's public identifier belongs to its immutable audit row.
ALTER TABLE audit_events ADD COLUMN event_id text;
CREATE UNIQUE INDEX audit_event_public_id ON audit_events(event_id) WHERE event_id IS NOT NULL;

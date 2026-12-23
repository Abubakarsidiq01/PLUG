-- Performance indexes for request_matches, suppliers, sms_outbox, reservations, and audit refusals.
CREATE INDEX IF NOT EXISTS request_matches_request_idx ON request_matches(request_id);
CREATE INDEX IF NOT EXISTS suppliers_matching_idx ON suppliers(place_id, verification_status, consent_state)
    WHERE verification_status = 'verified';
CREATE INDEX IF NOT EXISTS suppliers_skills_gin_idx ON suppliers USING GIN (skill_tags);
CREATE INDEX IF NOT EXISTS sms_outbox_lease_idx ON sms_outbox(lease_until) WHERE status = 'queued';
CREATE INDEX IF NOT EXISTS sms_outbox_supplier_tpl_idx ON sms_outbox(supplier_id, template, created_at DESC);
CREATE INDEX IF NOT EXISTS sms_outbox_request_idx ON sms_outbox(request_id) WHERE request_id IS NOT NULL;
CREATE INDEX IF NOT EXISTS request_reservations_offer_idx ON request_reservations(offer_id, created_at DESC, id DESC);
CREATE INDEX IF NOT EXISTS audit_events_refusals_idx ON audit_events(id DESC) WHERE reason LIKE 'restricted_intent:%';

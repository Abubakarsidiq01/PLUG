-- Expand-only P3.S5 schema: SMS offers, SMS outreach matches and per-context hint memory.
-- Extends request_matches (channel, supplier_id, hints) and request_offers (source = 'sms', supplier_id)
-- so SMS and portal offers share one Offer table and one combined fan-out cap.

-- request_matches now holds both app provider matches (provider_id) and SMS supplier matches (supplier_id).
ALTER TABLE request_matches DROP CONSTRAINT request_matches_pkey;
ALTER TABLE request_matches ADD PRIMARY KEY (match_id);
ALTER TABLE request_matches ALTER COLUMN provider_id DROP NOT NULL;
ALTER TABLE request_matches ADD COLUMN channel TEXT NOT NULL DEFAULT 'app' CHECK (channel IN ('app','sms'));
ALTER TABLE request_matches ADD COLUMN supplier_id TEXT REFERENCES suppliers(id) ON DELETE CASCADE;
ALTER TABLE request_matches ADD COLUMN hint_count SMALLINT NOT NULL DEFAULT 0 CHECK (hint_count >= 0);
ALTER TABLE request_matches ADD COLUMN context_closed_at TIMESTAMPTZ;
ALTER TABLE request_matches ADD COLUMN late_hint_sent_at TIMESTAMPTZ;
ALTER TABLE request_matches ADD CONSTRAINT request_matches_recipient_check
    CHECK ((channel = 'app' AND provider_id IS NOT NULL AND supplier_id IS NULL)
        OR (channel = 'sms' AND supplier_id IS NOT NULL AND provider_id IS NULL));
CREATE UNIQUE INDEX request_matches_req_provider_idx ON request_matches(request_id, provider_id) WHERE provider_id IS NOT NULL;
CREATE UNIQUE INDEX request_matches_req_supplier_idx ON request_matches(request_id, supplier_id) WHERE supplier_id IS NOT NULL;
CREATE INDEX request_matches_supplier_idx ON request_matches(supplier_id, notified_at DESC) WHERE supplier_id IS NOT NULL;

-- Reservation contexts track their own single unparseable hint and late-reply memory.
ALTER TABLE request_reservations ADD COLUMN hint_count SMALLINT NOT NULL DEFAULT 0 CHECK (hint_count >= 0);
ALTER TABLE request_reservations ADD COLUMN late_hint_sent_at TIMESTAMPTZ;

-- request_offers gains source = 'sms' and supplier_id; sms offers carry the supplier's place and distance_m, never a note.
ALTER TABLE request_offers DROP CONSTRAINT request_offers_source_check,
    DROP CONSTRAINT request_offers_portal_check,
    DROP CONSTRAINT request_offers_portal_distance_check;
ALTER TABLE request_offers ADD COLUMN supplier_id TEXT REFERENCES suppliers(id) ON DELETE SET NULL;
ALTER TABLE request_offers ADD CONSTRAINT request_offers_source_check CHECK (source IN ('seed','sms','portal'));
ALTER TABLE request_offers ADD CONSTRAINT request_offers_non_portal_note_check CHECK (source = 'portal' OR note IS NULL);
ALTER TABLE request_offers ADD CONSTRAINT request_offers_distance_check CHECK (source = 'seed' OR distance_m IS NOT NULL);
ALTER TABLE request_offers ADD CONSTRAINT request_offers_sms_supplier_check CHECK ((source = 'sms') = (supplier_id IS NOT NULL));
CREATE UNIQUE INDEX request_offers_supplier_idx ON request_offers(request_id, supplier_id) WHERE source = 'sms';

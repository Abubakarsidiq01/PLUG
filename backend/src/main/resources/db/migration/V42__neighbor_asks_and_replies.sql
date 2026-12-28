-- Neighbor help steps 3-4 (contract 0.14.0). One neighbor_asks row per (request, helper) fan-out.
-- ids are random (nbr_, nrp_), never derived from the request id. distance_m is stored already
-- fuzzed, so the per-(ask, helper) offset stays fixed. No coordinates, names or request text here.
CREATE TABLE neighbor_asks (
    id text PRIMARY KEY CHECK (id ~ '^nbr_[A-Za-z0-9-]+$'),
    request_id text NOT NULL REFERENCES requests(id) ON DELETE CASCADE,
    asker_id text NOT NULL REFERENCES users(id) ON DELETE CASCADE,
    helper_id text NOT NULL REFERENCES users(id) ON DELETE CASCADE,
    distance_m integer NOT NULL CHECK (distance_m BETWEEN 500 AND 3500 AND distance_m % 500 = 0),
    created_at timestamptz NOT NULL,
    UNIQUE (request_id, helper_id)
);
CREATE INDEX neighbor_asks_helper ON neighbor_asks(helper_id, created_at);
CREATE INDEX neighbor_asks_asker ON neighbor_asks(asker_id, created_at);
CREATE INDEX neighbor_asks_created ON neighbor_asks(created_at);

-- One reply per ask (so per helper per request); price_cents NULL means free.
CREATE TABLE neighbor_replies (
    id text PRIMARY KEY CHECK (id ~ '^nrp_[A-Za-z0-9-]+$'),
    ask_id text NOT NULL UNIQUE REFERENCES neighbor_asks(id) ON DELETE CASCADE,
    request_id text NOT NULL REFERENCES requests(id) ON DELETE CASCADE,
    price_cents integer CHECK (price_cents BETWEEN 1 AND 500000),
    note text CHECK (char_length(note) BETWEEN 1 AND 200),
    replied_at timestamptz NOT NULL,
    accepted_at timestamptz
);
CREATE INDEX neighbor_replies_request ON neighbor_replies(request_id, replied_at);
-- The accept race: at most one accepted reply per request, whatever the application does.
CREATE UNIQUE INDEX neighbor_replies_one_accept ON neighbor_replies(request_id) WHERE accepted_at IS NOT NULL;

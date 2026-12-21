ALTER TABLE request_constraints DROP CONSTRAINT request_constraints_budget_cents_check,
    ADD CONSTRAINT request_constraints_budget_cents_check CHECK (budget_cents > 0);
ALTER TABLE request_offers DROP CONSTRAINT request_offers_price_cents_check,
    ADD CONSTRAINT request_offers_price_cents_check CHECK (price_cents > 0);
ALTER TABLE supplier_seeds DROP CONSTRAINT supplier_seeds_price_cents_check,
    ADD CONSTRAINT supplier_seeds_price_cents_check CHECK (price_cents > 0);

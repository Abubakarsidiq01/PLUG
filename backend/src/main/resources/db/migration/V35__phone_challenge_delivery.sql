-- Existing challenges were committed only after the sender accepted the code.
ALTER TABLE phone_challenges ADD COLUMN delivery_accepted boolean NOT NULL DEFAULT true;

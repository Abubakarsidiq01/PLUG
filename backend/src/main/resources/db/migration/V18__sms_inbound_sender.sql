-- P3.S9 review: staff see a masked sender for inbound texts with no supplier row (contract listMessages). Expand only.
-- The last two digits only, as sms_suppressions keeps; never the number.
ALTER TABLE sms_inbound_log ADD COLUMN phone_last2 TEXT CHECK (phone_last2 ~ '^[0-9]{2}$');

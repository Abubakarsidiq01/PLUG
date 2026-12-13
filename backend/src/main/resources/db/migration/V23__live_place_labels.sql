-- A curator can distinguish branches with a public neighbourhood or landmark.
-- Never derive a label from a requester's coordinates or a street address.
ALTER TABLE live_places ADD COLUMN branch_label text
    CHECK (branch_label IS NULL OR length(trim(branch_label)) BETWEEN 1 AND 60);

CREATE VIEW live_directory AS
SELECT p.id, p.name AS base_name,
       CASE WHEN l.branch_label IS NULL THEN p.name
            ELSE p.name || ' · ' || trim(l.branch_label) END AS display_name
FROM live_places l JOIN places p ON p.id=l.place_id
WHERE l.approved AND length(p.id)<=64
  AND (l.branch_label IS NULL OR length(p.name)+3+length(trim(l.branch_label))<=120);

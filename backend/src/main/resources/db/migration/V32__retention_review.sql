-- Private pilot. Derive work from the authoritative transaction so old binaries,
-- retries and restores all see the same deadlines. Never infer erasure from age.
CREATE INDEX deleted_users_by_time ON users(deleted_at) WHERE status='deleted';
CREATE INDEX report_resolution_by_time ON audit_events(resource_id,occurred_at)
    WHERE action='report_resolved' AND resource='safety_report';

CREATE VIEW retention_review AS
    SELECT 'history'::text AS category, id AS reference_id,
           deleted_at AS started_at, deleted_at + interval '24 hours' AS due_at
      FROM users WHERE status='deleted'
    UNION ALL
    SELECT 'closed_case', r.id, decision.closed_at, decision.closed_at + interval '720 hours'
      FROM safety_reports r
      LEFT JOIN LATERAL (
          SELECT max(a.occurred_at) AS closed_at FROM audit_events a
           WHERE a.action='report_resolved' AND a.resource='safety_report' AND a.resource_id=r.id
      ) decision ON true
     WHERE r.status IN ('substantiated','dismissed')
    UNION ALL
    SELECT 'open_case', id, submitted_at, submitted_at + interval '720 hours'
      FROM safety_reports WHERE status IN ('received','reviewing');

-- Missing closure evidence requires review immediately. Export counts only.
CREATE VIEW retention_review_counts AS
    SELECT category, count(*) AS total,
           count(*) FILTER (WHERE due_at IS NULL OR due_at <= now()) AS review_due,
           count(*) FILTER (WHERE due_at IS NULL) AS missing_evidence,
           min(due_at) AS earliest_deadline
      FROM retention_review GROUP BY category;

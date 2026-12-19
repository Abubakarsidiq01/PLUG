-- Review the current suppression boundary and the latest consent event per supplier.
-- No raw numbers, hashes, message content or participant references leave this query.
WITH latest AS (
    SELECT DISTINCT ON (supplier_id) supplier_id, state, version
    FROM supplier_consent_events ORDER BY supplier_id, occurred_at DESC, id DESC
), checked AS (
    SELECT s.consent_state, e.state AS recorded, e.version IS DISTINCT FROM s.consent_version AS version_mismatch,
           x.state AS suppression
    FROM suppliers s LEFT JOIN latest e ON e.supplier_id=s.id
    LEFT JOIN sms_suppressions x ON x.phone_hash=s.phone_hash
)
SELECT json_build_object(
    'suppliers', count(*),
    'consent_mismatches', count(*) FILTER (WHERE recorded IS DISTINCT FROM consent_state OR version_mismatch),
    'revocation_mismatches', count(*) FILTER (WHERE (consent_state='revoked') <> coalesce(suppression='revoked',false)),
    'weekly_stop_events', (SELECT count(*) FROM supplier_consent_events
        WHERE state='revoked' AND source IN ('carrier','sms_keyword')
          AND occurred_at>=now()-interval '168 hours' AND occurred_at<now()),
    'queued_outreach_for_review', (SELECT count(*) FROM sms_outbox o JOIN suppliers s ON o.supplier_id=s.id
        LEFT JOIN sms_suppressions x ON x.phone_hash=s.phone_hash
        WHERE o.template='outreach' AND o.status='queued' AND
        (s.consent_state<>'granted' OR s.verification_status<>'verified' OR x.state='revoked' OR x.paused_until>now()))
) FROM checked;

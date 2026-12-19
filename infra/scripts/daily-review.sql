-- One snapshot. Supply only aggregate output to the owner, never the source rows.
WITH period AS (
    SELECT now() AS until_at, now() - interval '24 hours' AS since_at
), cohort AS (
    SELECT id, status, created_at FROM requests, period
    WHERE created_at >= since_at AND created_at < until_at
), verified AS (
    SELECT r.id, min(o.observed_at) - r.created_at AS delay, count(*) AS offers
    FROM cohort r JOIN request_offers o ON o.request_id=r.id
    WHERE o.truth_label='confirmed' AND o.source IN ('portal','sms')
      AND o.observed_at >= r.created_at AND o.observed_at < now()
    GROUP BY r.id,r.created_at
), replies AS (
    SELECT count(*) AS notified, count(m.replied_at) AS answered,
           count(*) FILTER (WHERE m.declined_at IS NOT NULL) AS declined
    FROM request_matches m, period
    WHERE m.notified_at >= since_at AND m.notified_at < until_at
),
recipients AS (
    SELECT channel, coalesce(provider_id,supplier_id) AS recipient,
           bool_or(replied_at IS NOT NULL) AS replied,
           bool_and(silence_checked_at IS NOT NULL) AS elapsed
    FROM request_matches, period
    WHERE notified_at >= since_at AND notified_at < until_at AND NOT safety_closed
    GROUP BY channel, coalesce(provider_id,supplier_id)
), sampled AS (
    SELECT id FROM requests WHERE status='completed' ORDER BY random() LIMIT 10
), checked AS (
    SELECT s.id, EXISTS (
        SELECT FROM request_reservations v JOIN request_offers o
          ON o.id=v.offer_id AND o.request_id=v.request_id
        WHERE v.request_id=s.id AND v.status='confirmed' AND v.confirmed_at IS NOT NULL
          AND v.confirmed_at >= v.created_at AND v.confirmed_at <= v.confirm_by
          AND v.provider_id=coalesce(o.provider_id,o.supplier_id)
          AND o.truth_label='confirmed' AND o.source IN ('portal','sms')
          AND o.available_at + interval '3 hours' <= now()
    ) AS consistent FROM sampled s
)
SELECT json_build_object(
    'window_start', since_at, 'window_end', until_at,
    'requests', (SELECT count(*) FROM cohort),
    'recorded_completions', (SELECT count(*) FROM cohort WHERE status='completed'),
    'verified_offers', (SELECT coalesce(sum(offers),0) FROM verified),
    'requests_with_verified_offer', (SELECT count(*) FROM verified),
    'median_first_offer_seconds', (SELECT round((percentile_cont(0.5) WITHIN GROUP
        (ORDER BY extract(epoch FROM delay)))::numeric, 3) FROM verified),
    'invitations', notified, 'replies', answered, 'declines', declined,
    'supplier_response_rate', round(answered::numeric / nullif(notified,0),4),
    'providers_matched', (SELECT count(*) FROM recipients),
    'providers_replied', (SELECT count(*) FROM recipients WHERE replied),
    'providers_silent', (SELECT count(*) FROM recipients WHERE NOT replied AND elapsed),
    'providers_waiting', (SELECT count(*) FROM recipients WHERE NOT replied AND NOT elapsed),
    'completed_sample_size', (SELECT count(*) FROM checked),
    'state_mismatches', (SELECT count(*) FROM checked WHERE NOT consistent),
    'manual_recoveries', (SELECT count(*) FROM audit_events WHERE action='recovery'
        AND resource='request' AND occurred_at>=since_at AND occurred_at<until_at),
    'sms_revocations', (SELECT count(*) FROM supplier_consent_events WHERE state='revoked'
        AND source IN ('sms_keyword','carrier') AND occurred_at>=since_at AND occurred_at<until_at),
    'outbox_pending', (SELECT count(*) FROM sms_outbox WHERE status='queued'),
    'outbox_dead_letters', (SELECT count(*) FROM sms_outbox WHERE status='dead_lettered'),
    'privacy_reviews_due', (SELECT coalesce(sum(review_due),0) FROM retention_review_counts)
) FROM period CROSS JOIN replies;

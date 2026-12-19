# Local webhook burst · December 19, 2026

The one-minute run processed 6,000 simulated inbound requests. Each of 60 synthetic supplier messages arrived 100 times concurrently. The test observed 60 consent transitions and suppressed 5,940 duplicates. Every delivery returned the expected empty TwiML response. No carrier connection was used.

The first attempt expected PLUG to send a reply for a plain STOP. The test now alternates plain STOP, where the carrier handles the response and PLUG queues none, with a natural-language opt-out, where PLUG queues exactly one confirmation. Each round asserts one claim, one revocation and the appropriate reply count.

To repeat, configure a fresh disposable PostGIS database with the test-only environment from the backend workflow. Run from the root.

```sh
PLUG_LOCAL_WEBHOOK_DRILL=YES ./backend/dev databaseTest --rerun-tasks \
  --tests '*TwilioWebhookTest.oneMinuteOfConcurrentRetriesClaimsEveryMessageOnce'
```

This harness uses Spring MockMvc with PostGIS. Ingress, TLS, real carrier delivery and staging throughput require separate checks.

## Separate outbound backlog drill

`OutboundSmsWorkerTest.unrenderableHeadOfBacklogFailsOnceAndDoesNotBlockLaterBatches` passed in the December 19 database suite. An outreach row missing its required parameters failed on its first attempt. The next 29 valid messages reached the fake gateway once each in batches of 9, 10 and 10. A fourth pass sent nothing. This covers a malformed template at the head of the local outbox. It does not establish external queue or carrier recovery.

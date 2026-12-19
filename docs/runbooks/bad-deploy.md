# Runbook — A release is failing in production

[Person One](../OWNERSHIP.md) owns incident response and the recovery decision.

## Steps

1. Stop the rollout. Record the incident time, failing artifact digest, environment, migration version and last known healthy digest.
2. Disable the affected feature if a tested switch exists. Confirm whether the error rate falls.
3. Check the previous artifact against the current schema in staging. If incompatible, isolate writes and plan a forward fix. Never undo an applied migration in place.
4. Use the deployment platform to redeploy the previous verified artifact with the intended environment configuration. Verify the active digest. If the target or previous digest is unknown, keep the rollout paused.
5. Verify readiness, a real transaction and its correlated server trace. Record recovery time, errors and latency. Keep the incident open if the transaction fails.
6. Tell testers, briefly and honestly.
7. Only then reproduce in staging and find the cause.
8. Write the incident note, including which test would have caught it.

## After

- Incident note in `docs/incidents/` the same day
- Any new risk added to `open_risks` in `PROJECT_STATE.json`
- If the drill in Phase 6 did not cover this, add it

import assert from 'node:assert/strict';

// Evidence must cover the same cohort and have been reconciled by the operator.
// A scheduled booking or automatic status transition alone cannot establish attendance.
export function review(snapshot, { kept = null, spendCents = null } = {}) {
  const { requests, recorded_completions: completed, verified_offers: offers,
    requests_with_verified_offer: matched, completed_sample_size: sampled, state_mismatches: mismatches } = snapshot;
  const count = n => Number.isSafeInteger(n) && n >= 0;
  assert([requests, completed, offers, matched, sampled, mismatches].every(count));
  assert(completed <= requests && matched <= requests && matched <= offers && mismatches <= sampled && sampled <= 10);
  assert(kept === null || (count(kept) && kept <= completed && kept <= matched));
  assert(spendCents === null || count(spendCents));
  return {
    ...snapshot,
    verified_fulfilment_rate: kept === null || !requests ? null : kept / requests,
    reservation_completion_rate: kept === null || !offers ? null : kept / offers,
    cost_per_fulfilment_cents: !kept || spendCents === null ? null : spendCents / kept,
    state_review: mismatches ? 'investigate_p1' : sampled ? 'verify_with_participants' : 'no_sample',
  };
}

// One observation per question in the selected cohort, after resolving live evidence.
export function placeReview(observations) {
  const seen = new Set();
  let unknown = 0;
  let asking = 0;
  for (const { id, status } of observations) {
    assert(typeof id === 'string' && id.length && !seen.has(id));
    seen.add(id);
    assert(['unknown', 'asking', 'answered'].includes(status));
    if (status === 'unknown') unknown++;
    if (status === 'asking') asking++;
  }
  const resolved = seen.size - asking;
  return { resolved, asking, unknown, unknown_rate: resolved ? unknown / resolved : null };
}

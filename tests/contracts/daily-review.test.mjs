import assert from 'node:assert/strict';
import test from 'node:test';
import { expansionReview } from '../../tools/expansion-review.mjs';
import { review, placeReview } from '../../tools/daily-review.mjs';

const day = { requests: 8, verified_offers: 6, requests_with_verified_offer: 4,
  recorded_completions: 3, completed_sample_size: 3, state_mismatches: 0 };

test('timed completions are never treated as attendance evidence', () => {
  const report = review(day);
  assert.equal(report.verified_fulfilment_rate, null);
  assert.equal(report.reservation_completion_rate, null);
  assert.equal(report.cost_per_fulfilment_cents, null);
  assert.equal(report.state_review, 'verify_with_participants');
  assert.equal(review({ ...day, state_mismatches: 1 }).state_review, 'investigate_p1');
});

test('kept appointments use separate request and offer denominators', () => {
  const result = review(day, { kept: 2, spendCents: 125 });
  assert.equal(result.verified_fulfilment_rate, 0.25);
  assert.equal(result.reservation_completion_rate, 2 / 6);
  assert.equal(result.cost_per_fulfilment_cents, 62.5);
  assert.equal(review(day, { kept: 2 }).cost_per_fulfilment_cents, null);
  assert.equal(review(day, { kept: 0, spendCents: 120 }).cost_per_fulfilment_cents, null);
  assert.equal(review(day, { kept: 0 }).verified_fulfilment_rate, 0);
});

test('inconsistent evidence and negative costs are rejected', () => {
  for (const kept of [-1, 0.5, 4, '2']) assert.throws(() => review(day, { kept }));
  assert.throws(() => review(day, { spendCents: -1 }));
  assert.throws(() => review({ ...day, completed_sample_size: 11 }));
  assert.throws(() => review({ ...day, state_mismatches: 4 }));
});


test('place outcome counts exclude pending questions and duplicate observations', () => {
  const open = { id: 'a', status: 'asking' };
  assert.equal(placeReview([open]).unknown_rate, null);
  assert.deepEqual(placeReview([open, { id: 'b', status: 'unknown' }, { id: 'c', status: 'answered' }]),
    { resolved: 2, asking: 1, unknown: 1, unknown_rate: 0.5 });
  assert.throws(() => placeReview([open, open]));
  assert.throws(() => placeReview([{ id: 'd', status: 'invalid' }]));
});

const now = Date.parse('2026-01-11T14:00Z');
const days = Array.from({ length: 30 }, (_, i) => ({
  date: new Date(now - (30 - i) * 86400000).toISOString().slice(0, 10),
  environment: 'beta', device: 'physical', receipt: 'fixture-' + i,
  smoke: true, unexplainedStateErrors: 0, securityReviewed: true, supplyReviewed: true, incidentActionsOpen: 0,
}));

test('only complete prior UTC dates count and no result approves expansion', () => {
  assert.equal(expansionReview([], now).accepted, 0);
  const complete = expansionReview(days, now);
  assert.equal(complete.streak, 30);
  assert.equal(complete.decision, 'owner_review_required');
  const gap = expansionReview([...days.slice(0, 28), days[29], { ...days[28], date: '2026-01-11' }], now);
  assert.equal(gap.streak, 1);
  assert.equal(gap.decision, 'hold');
  assert.equal(expansionReview([...days, days[29]], now).accepted, 29);
});

test('simulation, duplicate receipts, unresolved incidents or missing reviews keep the hold', () => {
  for (const change of [{ device: 'simulator' }, { environment: 'local' }, { receipt: ' fixture-1 ' },
    { smoke: false }, { securityReviewed: null }, { supplyReviewed: false }, { unexplainedStateErrors: 1 },
    { incidentActionsOpen: 1 }]) {
    const result = expansionReview([...days.slice(0, 29), { ...days[29], ...change }], now);
    assert.equal(result.decision, 'hold');
    assert.equal(result.streak, 0);
  }
});

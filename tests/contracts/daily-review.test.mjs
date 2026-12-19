import assert from 'node:assert/strict';
import test from 'node:test';
import { review } from '../../tools/daily-review.mjs';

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

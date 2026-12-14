import test from 'node:test';
import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';
import Ajv2020 from 'ajv/dist/2020.js';
import addFormats from 'ajv-formats';
import { parse } from 'yaml';
import { root, contract, validateSchema } from './validate.mjs';

const draft = parse(readFileSync(new URL('contracts/proposals/p5/trust.yaml', root), 'utf8'));
const ajv = new Ajv2020();
addFormats(ajv);
const check = Object.fromEntries(Object.entries(draft.schemas).map(([k, v]) => [k, ajv.compile(v)]));

test('P5 proposed ratings allow the endpoints but reject forged ownership and status', () => {
  for (const score of [0, 50, 100]) assert(check.Rating({ score }));
  for (const score of [-1, 101, 2.5, '42', null]) assert(!check.Rating({ score }));
  for (const patch of [{ review: ' ' }, { review: 'x'.repeat(1001) }, { completed: true }, { user_id: 'usr_other' }]) {
    assert(!check.Rating({ score: 80, ...patch }));
  }
  assert.deepEqual(draft.operations.filter(op => op.method === 'POST' && op.path.endsWith('/rating')).map(op => [op.method, op.roles]),
    [['POST', ['customer']]]);
});

test('P5 admin mutations require step-up, owner, revision and reason', () => {
  for (const op of draft.operations) {
    assert(check[op.output]);
    if (op.method === 'GET') continue;
    assert(check[op.input]);
    if (!op.path.startsWith('/admin/')) continue;
    assert.deepEqual(op.roles, ['owner']);
    assert.equal(op.step_up, true);
    assert.equal(op.output, 'AuditEvent');
    for (const field of ['revision', 'reason']) assert(draft.schemas[op.input].required.includes(field));
  }
  assert(check.Recovery({ action: 'retry_routing', reason: 'Worker timed out', revision: 2 }));
  assert(!check.Recovery({ action: 'retry_routing', reason: ' ', revision: 2 }));
  assert(!check.Recovery({ action: 'retry_routing', reason: 'Retry', revision: 0 }));
  assert(!check.DeleteConfirmation({ confirm: true }));
  assert(!check.Block({ blocked: true, user_id: 'usr_other' }));
});

test('P5 trust defaults preserve the manual hold period and new-provider rules', () => {
  const { weights, minimum_jobs, minimum_skill_jobs, badge } = draft.reputation;
  assert.equal(Object.values(weights).reduce((sum, value) => sum + value, 0), 100);
  assert.deepEqual([minimum_jobs, minimum_skill_jobs], [3, 5]);
  assert.deepEqual([badge.minimum_jobs, badge.distinct_customers, badge.minimum_score, badge.continuous_days,
    badge.clean_days, badge.remove_below, badge.reearn_days], [25, 15, 92, 60, 90, 85, 60]);
});

test('P5 v2 hides immature scores and cannot publish an ineligible badge', () => {
  const score = (state, completed_jobs, value) => ({ state, completed_jobs, value });
  const profile = { version: 'v2', updated_at: '2026-12-13T00:00:00Z', verified: false,
    overall: score('new', 2, null), skills: { braids: score('too_new', 2, null) } };
  const valid = patch => check.ReputationV2({ ...profile, ...patch });
  assert(valid({}));
  assert(!valid({ overall: score('new', 2, 0) }));
  assert(valid({ overall: score('scored', 3, 0) }));
  assert(!valid({ overall: score('scored', 3, null) }));
  assert(!valid({ skills: { braids: score('scored', 4, 100) } }));
  profile.overall = score('scored', 25, 85);
  assert(valid({ verified: true, skills: { braids: score('scored', 5, 94) } }));
  assert(!valid({ verified: true, overall: score('scored', 24, 100) }));
  assert(!valid({ verified: true, overall: score('scored', 25, 84) }));
  assert(!valid({ version: 'v1' }));
});

test('Only moderated reviews can show text or accept a dispute', () => {
  const item = { rating_id: 'rat_demo', score: 90, submitted_at: '2026-12-13T00:00:00Z',
    status: 'published', can_dispute: true, review: 'Good work' };
  validateSchema('ProviderReviews', [item]);
  for (const status of ['overturned', 'held']) {
    const hidden = { ...item, status, can_dispute: false, review: null };
    validateSchema('ProviderReviews', [hidden]);
    assert.throws(() => validateSchema('ProviderReviews', [{ ...hidden, can_dispute: true }]));
    assert.throws(() => validateSchema('ProviderReviews', [{ ...hidden, review: 'private' }]));
  }
  assert.throws(() => validateSchema('ProviderReviews', [{ ...item, status: 'submitted' }]));
  assert.throws(() => validateSchema('ProviderReviews', [{ ...item, customer_id: 'usr_test' }]));
});

test('The rating pilot exposes only the verified decision path and a versioned private preview', () => {
  const path = contract.paths['/v1/admin/cases/{case_id}/decision'].post;
  assert(path.parameters.some(h => h.name === 'X-Rating-Approval' && h.required));
  assert.deepEqual(path.security, [{ plugSession: [] }]);
  assert.deepEqual(contract.components.schemas.ReputationV2, draft.schemas.ReputationV2);
  validateSchema('DisputeReceipt', { case_id: 'case_demo', status: 'received' });
  assert.throws(() => validateSchema('RatingDecision', { reason: 'Yes', revision: 1, outcome: 'dismiss' }));
});

import test from 'node:test';
import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';
import Ajv2020 from 'ajv/dist/2020.js';
import addFormats from 'ajv-formats';
import { parse } from 'yaml';
import { root } from './validate.mjs';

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
  assert.deepEqual(draft.operations.filter(op => op.path.endsWith('/rating')).map(op => [op.method, op.roles]),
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

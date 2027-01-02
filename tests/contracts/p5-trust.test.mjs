import test from 'node:test';
import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';
import Ajv2020 from 'ajv/dist/2020.js';
import addFormats from 'ajv-formats';
import { parse } from 'yaml';
import { root, contract, validateSchema, responseSchema, readJSON } from './validate.mjs';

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

const account = JSON.parse(readFileSync(new URL('contracts/proposals/p5/account.json', root), 'utf8'));
const operation = (method, path) => draft.operations.find(op => op.method === method && op.path === path);

test('Account examples validate and reject injected identity or authority', () => {
  for (const [name, example] of Object.entries(account)) {
    assert(check[name](example), name);
    for (const field of ['user_id', 'role', 'target_id']) {
      assert(!check[name]({ ...example, [field]: 'usr_other' }), name);
    }
  }
  assert(!check.Report({ ...account.Report, detail: ' ' }));
  assert(!check.Report({ ...account.Report, detail: 'x'.repeat(501) }));
  assert(!check.Report({ ...account.Report, category: 'suspend' }));
});

test('Account controls have matching reads and require a current revision', () => {
  for (const [path, name] of [['/me/blocks/{interaction_id}', 'Block'], ['/me/notifications', 'Preferences'],
    ['/me/privacy', 'Privacy']]) {
    const read = operation('GET', path);
    const write = operation('PUT', path);
    assert.deepEqual([read.output, write.input, write.output], [name, name, name]);
    assert.deepEqual(read.roles, name === 'Privacy' ? ['provider'] : ['customer', 'provider']);
    assert.deepEqual(write.roles, read.roles);
    for (const revision of [undefined, 0, -1, 1.5, '1']) assert(!check[name]({ ...account[name], revision }));
  }
  assert(!check.Block({ ...account.Block, blocked: 'true' }));
  assert(!check.Privacy({ ...account.Privacy, accepting: true }));
});

test('Push categories match preferences and exclude private content and consent changes', () => {
  const kinds = Object.keys(account.Preferences).filter(k => k !== 'revision');
  assert.deepEqual(draft.schemas.PushEvent.properties.kind.enum, kinds);
  for (const kind of kinds) {
    assert(check.PushEvent({ ...account.PushEvent, kind }));
    assert(!check.Preferences({ ...account.Preferences, [kind]: undefined }));
  }
  for (const key of ['sms', 'scout_enrolled', 'apns_authorized']) assert(!check.Preferences({ ...account.Preferences, [key]: true }));
  for (const key of ['coordinates', 'detail', 'question']) assert(!check.PushEvent({ ...account.PushEvent, [key]: 'private' }));
});

test('Deletion requires explicit intent, challenge and proof without echoing proof', () => {
  const start = operation('POST', '/me/deletion-challenge');
  const finish = operation('DELETE', '/me');
  assert.deepEqual([start.input, start.output, finish.input, finish.output, finish.step_up],
    ['DeleteIntent', 'Challenge', 'DeleteConfirmation', 'DeletionReceipt', true]);
  assert.deepEqual(start.roles, ['customer', 'provider']);
  assert.deepEqual(finish.roles, start.roles);
  assert(!check.DeleteConfirmation(account.DeleteIntent));
  for (const patch of [{ confirm: true }, { challenge_id: 'usr_other' }, { proof: 'short' }, { proof: ' '.repeat(48) }]) {
    assert(!check.DeleteConfirmation({ ...account.DeleteConfirmation, ...patch }));
  }
  for (const name of ['Challenge', 'DeletionReceipt']) assert(!check[name]({ ...account[name], proof: account.DeleteConfirmation.proof }));
});

test('Provider and supplier suspension both require a reason and positive revision', () => {
  for (const path of ['/admin/providers/{user_id}/suspension', '/admin/suppliers/{supplier_id}/suspension']) {
    assert.equal(operation('POST', path).input, 'Suspension');
  }
  assert(check.Suspension({ ...account.Suspension, suspended: false }));
  for (const patch of [{ reason: ' ' }, { revision: 0 }, { suspended: 1 }]) assert(!check.Suspension({ ...account.Suspension, ...patch }));
});

test('Safety operations require authenticated reads and retry keys on writes', () => {
  for (const [name, schema, path] of [
    ['Block', 'InteractionBlock', '/v1/me/blocks/{interaction_id}'],
    ['Preferences', 'NotificationPreferences', '/v1/me/notifications'],
    ['Privacy', 'ProviderPrivacy', '/v1/me/privacy'],
    ['Report', 'SafetyReport', '/v1/reports'],
  ]) {
    const item = contract.paths[path];
    const result = name === 'Report' ? 'SafetyCaseReceipt' : schema;
    assert.deepEqual(contract.components.schemas[schema], draft.schemas[name]);
    validateSchema(result, readJSON(`fixtures/account.${name}/success.json`));
    for (const method of name === 'Report' ? ['post'] : ['get', 'put']) {
      const op = item[method];
      assert.deepEqual(op.security, [{ plugSession: [] }]);
      assert.equal(responseSchema(path, method, method === 'post' ? 201 : 200), result);
      for (const status of [401, 403, 404, 429, 500]) assert.equal(responseSchema(path, method, status), 'Error');
      if (method === 'get') continue;
      assert.equal(op.requestBody.content['application/json'].schema.$ref, '#/components/schemas/' + schema);
      assert(op.parameters.some(p => p.$ref === '#/components/parameters/IdempotencyKeyHeader'));
      assert.equal(responseSchema(path, method, 409), 'Error');
    }
  }
});

test('Safety reports and receipts cannot use account IDs as interaction references', () => {
  validateSchema('SafetyReport', account.Report);
  assert.throws(() => validateSchema('SafetyReport', { ...account.Report, reference_id: 'usr_other' }));
  assert.throws(() => validateSchema('SafetyCaseReceipt', { ...account.CaseReceipt, case_id: 'usr_other' }));
  const pattern = new RegExp(contract.paths['/v1/me/blocks/{interaction_id}'].parameters[0].schema.pattern);
  assert(pattern.test('off_demo') && pattern.test('mat_demo'));
  assert(!pattern.test('usr_other') && !pattern.test('mat_../other'));
});

test('Safety queue exposes only pending reports and names only the reported account', () => {
  const path = '/v1/admin/reports';
  assert.deepEqual(contract.paths[path].get.security, [{ plugSession: [] }]);
  assert.equal(responseSchema(path, 'get', 200), 'SafetyReportQueue');
  const [row] = readJSON('fixtures/admin.getSafetyReportQueue/success.json');
  for (const field of ['subject', 'category', 'detail']) {
    assert.deepEqual(contract.components.schemas.SafetyReportQueue.items.properties[field],
      contract.components.schemas.SafetyReport.properties[field]);
  }
  validateSchema('SafetyReportQueue', []);
  validateSchema('SafetyReportQueue', [{ ...row, status: 'reviewing' }]);
  for (const patch of [{ status: 'resolved' }, { reporter: 'usr_demo' }, { reported_user_id: 'off_demo' }, { reference_id: 'off_demo' },
    { target_id: 'usr_other' }, { revision: 0 }, { detail: ' ' }]) {
    assert.throws(() => validateSchema('SafetyReportQueue', [{ ...row, ...patch }]));
  }
  assert.throws(() => validateSchema('SafetyReportQueue', Array(51).fill(row)));
});

test('Report approval is separate from rating approval and uses the same decision body at both steps', () => {
  const path = '/v1/admin/reports/{case_id}/';
  for (const step of ['challenge', 'decision']) {
    const op = contract.paths[path + step].post;
    assert.deepEqual(op.security, [{ plugSession: [] }]);
    assert(op.parameters.some(p => p.$ref === '#/components/parameters/IdempotencyKeyHeader'));
    assert.equal(op.requestBody.content['application/json'].schema.$ref, '#/components/schemas/SafetyReportDecision');
    assert.equal(responseSchema(path + step, 'post', 409), 'Error');
  }
  const approval = contract.paths[path + 'decision'].post.parameters.find(p => p.name === 'X-Report-Approval');
  assert(approval.required);
  const valid = new RegExp(approval.schema.pattern);
  assert(valid.test('report_' + 'x'.repeat(43)));
  assert(!valid.test('approval_' + 'x'.repeat(43)));
  assert.throws(() => validateSchema('SafetyReportChallenge', { expires_at: '2026-12-18T00:00:00Z', token: 'secret' }));
  const body = { outcome: 'substantiated', reason: 'Disclosure verified', revision: 1 };
  validateSchema('SafetyReportDecision', body);
  validateSchema('SafetyReportDecision', { ...body, outcome: 'dismissed' });
  for (const patch of [{ reason: ' ' }, { reason: undefined }, { revision: 0 }, { outcome: 'suspend' }, { role: 'owner' }]) {
    assert.throws(() => validateSchema('SafetyReportDecision', { ...body, ...patch }));
  }
});

test('Safety events identify the deciding owner and preserve only the permitted transition', () => {
  const event = readJSON('fixtures/admin.decideSafetyReport/success.json');
  for (const patch of [{ role: 'staff' }, { before: 'resolved' }, { after: 'suspended' },
    { action: 'case_decision' }, { detail: 'private' }, { request_id: '' }]) {
    assert.throws(() => validateSchema('SafetyReportEvent', { ...event, ...patch }));
  }
});

test('Recovery shows stalled requests without text, location or participant identifiers', () => {
  const [entry] = readJSON('fixtures/admin.getRecoveryQueue/success.json');
  validateSchema('RecoveryQueue', []);
  for (const patch of [{ user_id: 'usr_private' }, { text: 'private' }, { location: {} },
    { status: 'confirmed' }, { revision: 0 }, { request_id: 'case_demo' }]) {
    assert.throws(() => validateSchema('RecoveryQueue', [{ ...entry, ...patch }]));
  }
  assert.throws(() => validateSchema('RecoveryQueue', Array(51).fill(entry)));
});

test('Routing recovery requires a distinct approval, exact retry payload and original state', () => {
  const path = '/v1/admin/requests/{request_id}/recovery';
  for (const step of [path, path + '/challenge']) {
    const op = contract.paths[step].post;
    assert.deepEqual(op.security, [{ plugSession: [] }]);
    assert(op.parameters.some(p => p.$ref === '#/components/parameters/IdempotencyKeyHeader'));
    assert.equal(op.requestBody.content['application/json'].schema.$ref, '#/components/schemas/RecoveryDecision');
    assert.equal(responseSchema(step, 'post', 409), 'Error');
  }
  const approval = contract.paths[path].post.parameters.find(p => p.name === 'X-Recovery-Approval');
  assert(approval.required);
  const valid = new RegExp(approval.schema.pattern);
  assert(valid.test('recovery_' + 'x'.repeat(43)));
  assert(!valid.test('report_' + 'x'.repeat(43)));
  assert.throws(() => validateSchema('RecoveryChallenge', { expires_at: '2026-12-18T00:00:00Z', proof: 'secret' }));
  const body = { action: 'retry_routing', reason: 'Worker interrupted', revision: 1 };
  validateSchema('RecoveryDecision', body);
  for (const patch of [{ reason: ' ' }, { revision: 0 }, { action: 'cancel' }, { force: true }]) {
    assert.throws(() => validateSchema('RecoveryDecision', { ...body, ...patch }));
  }
  const event = readJSON('fixtures/admin.recoverRequest/success.json');
  validateSchema('RecoveryEvent', { ...event, after: 'expired' });
  for (const patch of [{ role: 'staff' }, { before: 'confirmed' }, { after: 'confirmed' }, { reason: '' }]) {
    assert.throws(() => validateSchema('RecoveryEvent', { ...event, ...patch }));
  }
});

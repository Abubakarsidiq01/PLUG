import test from 'node:test';
import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';
import Ajv2020 from 'ajv/dist/2020.js';
import addFormats from 'ajv-formats';
import { parse } from 'yaml';
import { contract, readJSON, root, validateSchema } from './validate.mjs';

const draft = parse(readFileSync(new URL('contracts/proposals/p4/now.yaml', root), 'utf8'));
const examples = readJSON('contracts/proposals/p4/examples.json');
const components = { ...contract.components, schemas: { ...contract.components.schemas, ...draft.components.schemas } };
const ajv = new Ajv2020({ strictSchema: false });
addFormats(ajv);
const schemas = Object.fromEntries(Object.keys(draft.components.schemas).map(name =>
  [name, ajv.compile({ components, $ref: '#/components/schemas/' + name })]));

test('P4 examples validate and every proposed operation requires a session', () => {
  for (const [name, body] of Object.entries(examples)) {
    assert(schemas[name](body), name + ': ' + ajv.errorsText(schemas[name].errors));
  }
  for (const [name, schema] of Object.entries(draft.components.schemas)) {
    assert.deepEqual(contract.components.schemas[name], schema);
  }
  assert.deepEqual(contract.paths['/v1/live-checks'].post['x-requester-limit'],
    { maximum: 4, rolling_seconds: 3600 });
  const ids = new Set();
  for (const [path, item] of Object.entries(draft.paths)) {
    assert.deepEqual(contract.paths[path], item);
    for (const [method, operation] of Object.entries(item)) {
      if (method === 'parameters') continue;
      assert(!ids.has(operation.operationId));
      ids.add(operation.operationId);
      assert.deepEqual(operation.security, [{ plugSession: [] }]);
      for (const status of ['401', '403', '429']) assert(operation.responses[status]);
      if (method === 'post') assert(operation.parameters.some(p => p.$ref?.endsWith('/IdempotencyKeyHeader')));
    }
  }
  assert.equal(ids.size, 9);
  function checkRefs(node) {
    if (!node || typeof node !== 'object') return;
    if (node.$ref) assert(node.$ref.slice(2).split('/').reduce((obj, key) => obj?.[key], { components }), node.$ref);
    Object.values(node).forEach(checkRefs);
  }
  checkRefs(draft);
});

test('P4 only accepts the structured options for the chosen topic', () => {
  const topics = { busy: 'quiet', line: '6-10', open: 'closed', parking: 'limited' };
  for (const [topic, option] of Object.entries(topics)) {
    assert(schemas.ScoutReply({ topic, option }));
    assert(schemas.ScoutReply({ topic, option: 'skip' }));
    for (const invalid of Object.values(topics).filter(value => value !== option)) {
      assert(!schemas.ScoutReply({ topic, option: invalid }));
    }
  }
  assert(!schemas.ScoutReply({ topic: 'other', option: 'free text' }));
  assert(!schemas.LiveCheckCreate({ ...examples.LiveCheckCreate, place_id: 'usr_demo' }));
});

test('P4 task, notification and reply reject identity, coordinates and free text', () => {
  for (const name of ['ScoutTask', 'ScoutNotification', 'LiveCheckCreate', 'ScoutReply']) {
    for (const field of ['user_id', 'requester_id', 'latitude', 'longitude', 'text', 'address']) {
      assert(!schemas[name]({ ...examples[name], [field]: 'private' }));
    }
  }
  assert(!schemas.ScoutReceipt({ ...examples.ScoutReceipt, outcome: 'skipped' }));
  assert(!schemas.ScoutReceipt({ ...examples.ScoutReceipt, credits_awarded: 2 }));
});

test('P4 human evidence and unverified web fallback cannot trade labels', () => {
  const human = examples.LiveCheck.result;
  const web = examples.NowResult;
  for (const truth_label of ['confirmed', 'recent', 'estimated']) {
    assert(schemas.HumanReport({ ...human.answer, truth_label }));
    assert(!schemas.WebFallback({ ...web.web_answer, truth_label }));
  }
  assert(!schemas.HumanReport({ ...human.answer, sources: [] }));
  assert(!schemas.HumanReport({ ...human.answer, truth_label: 'not_verified' }));
  assert(!schemas.WebFallback({ ...web.web_answer, verified: true }));
  const { verified, ...missing } = web.web_answer;
  assert(!schemas.WebFallback(missing));
  assert(!schemas.NowResult({ ...web, answer: human.answer }));
  assert(!schemas.NowResult({ ...human, web_answer: web.web_answer }));
  assert(schemas.NowResult({ ...web, web_answer: null }));
  assert(!schemas.LiveCheck({ ...examples.LiveCheck, status: 'asking' }));
});

test('P4 observations exclude skips, private data and mismatched options', () => {
  const observation = examples.PlaceObservation;
  for (const patch of [
    { reply: { topic: 'line', option: 'skip' } },
    { reply: { topic: 'line', option: 'full' } },
    { latitude: 30.25 }, { scout_id: 'private' },
    { reply: { ...observation.reply, longitude: -97.75 } },
    { observed_at: 'yesterday' },
  ]) assert.equal(schemas.PlaceObservation({ ...observation, ...patch }), false);
});

test('Scout opt-out never accepts location and opt-in requires coarse presence', () => {
  assert(schemas.ScoutPreference({ enabled: false }));
  assert(!schemas.ScoutPreference({ enabled: false, latitude: 30 }));
  assert(!schemas.ScoutPreference({ enabled: true }));
  assert(!schemas.ScoutPreference({ ...examples.ScoutPreference, longitude: -181 }));
});

test('Ask links only structured topics and public branch labels', () => {
  const branch = examples.LiveContext.places[0];
  assert.deepEqual(contract.components.schemas.PlaceQuestion.properties.live_context,
    { $ref: '#/components/schemas/LiveContext' });
  assert(schemas.LiveContext({ topic: 'busy', places: [] }));
  assert(!schemas.LiveContext({ topic: 'other', places: [branch] }));
  assert(!schemas.LiveContext({ topic: 'busy', places: [branch, branch] }));
  for (const extra of ['address', 'coordinates', 'latitude', 'requester_id', 'text']) {
    assert(!schemas.LiveContext({ topic: 'busy', places: [{ ...branch, [extra]: 'private' }] }));
  }
});

test('Ask web fallback requires explicit false, no replies and Unknown', () => {
  const place = readJSON('fixtures/asks.create/place-question.json').place_question;
  const web = examples.NowResult.web_answer;
  const valid = { ...place, web_answer: web };
  validateSchema('PlaceQuestion', valid);
  const { verified, ...incomplete } = web;
  for (const invalid of [incomplete, { ...web, verified: true },
    ...['confirmed', 'recent', 'estimated'].map(truth_label => ({ ...web, truth_label }))]) {
    assert.throws(() => validateSchema('PlaceQuestion', { ...valid, web_answer: invalid }));
  }
  for (const patch of [{ status: 'answered' }, { status: 'asking' },
    { answer: examples.LiveCheck.result.answer }, { progress: { notified: 1, opened: 1, answered: 1 } }]) {
    assert.throws(() => validateSchema('PlaceQuestion', { ...valid, ...patch }));
  }
});

test('hourly place trends accept sparse hours and exclude personal evidence', () => {
  const example = readJSON('contracts/examples/place-trends.json');
  validateSchema('PlaceTrends', example);
  validateSchema('PlaceTrends', { hours: [] });
  assert.throws(() => validateSchema('PlaceTrends', { hours: [{ ...example.hours[0], initials: 'AB' }] }));
  assert.throws(() => validateSchema('PlaceTrends', { hours: [{ hour_utc: 24, option: 'busy' }] }));
});

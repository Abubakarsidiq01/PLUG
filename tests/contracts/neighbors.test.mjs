import test from 'node:test';
import assert from 'node:assert/strict';
import Ajv2020 from 'ajv/dist/2020.js';
import addFormats from 'ajv-formats';
import { contract, readJSON } from './validate.mjs';

const ajv = new Ajv2020({ allErrors: true, strictSchema: false });
addFormats(ajv);
const check = name => ajv.compile({ $ref: `#/components/schemas/${name}`, components: contract.components });

test('neighbor preference update needs an area only when turning on', () => {
  const ok = check('NeighborPreferenceUpdate');
  assert(ok({ help_requests: false }));
  assert(ok({ help_requests: true, adult_confirmed: true, latitude: 40.71, longitude: -74.01 }));
  for (const bad of [{ help_requests: true }, { help_requests: true, latitude: 40.7 },
    { help_requests: true, latitude: 40.71, longitude: -74.01 },
    { help_requests: true, adult_confirmed: false, latitude: 40.71, longitude: -74.01 },
    { help_requests: true, adult_confirmed: true, latitude: 40.71, longitude: -181 },
    { help_requests: false, latitude: 40.7, longitude: -74 }, { help_requests: true, latitude: 91, longitude: 0 },
    { latitude: 1, longitude: 1 }, { help_requests: 'yes' }]) assert(!ok(bad), JSON.stringify(bad));
});

test('neighbor reply body: free or a typed price, short note, nothing else', () => {
  const ok = check('NeighborReplyCreate');
  assert(ok({ price_cents: null }));
  assert(ok({ price_cents: 1, note: 'x'.repeat(200) }));
  assert(ok({ price_cents: 500000 }));
  for (const bad of [{ price_cents: 500001 }, { price_cents: 0 }, { price_cents: -5 }, { price_cents: 1.5 }, { price_cents: '10' },
    { price_cents: null, note: 'x'.repeat(201) }, { price_cents: null, user_id: 'usr_x' }]) assert(!ok(bad), JSON.stringify(bad));
});

test('a neighbor ask shows no free text, coordinates or name', () => {
  const ok = check('NeighborAsk');
  const ask = { ask_id: 'nbr_1', service_name: 'Pipe repair', category: 'plumbing_minor', distance_m: 500,
    expires_at: '2026-12-27T20:00:00Z', replied: false };
  assert(ok(ask));
  for (const bad of [{ text: 'my pipe' }, { latitude: 1 }, { name: 'Ann' }, { distance_m: 730 }, { ask_id: 'ask_1' }])
    assert(!ok({ ...ask, ...bad }), JSON.stringify(bad));
});

test('neighbor replies are capped at five and carry no offer fields', () => {
  assert.equal(contract.components.schemas.NeighborReplyList.properties.items.maxItems, 5);
  const props = Object.keys(contract.components.schemas.NeighborReply.properties);
  for (const forbidden of ['offer_id', 'rank', 'score', 'status', 'booking', 'latitude']) assert(!props.includes(forbidden));
});

test('asker sees initials only after accept; fuzzed distance stays on 500 m steps', () => {
  const ok = check('NeighborReply');
  const reply = { reply_id: 'nrp_1', distance_m: 500, price_cents: null, currency: 'USD',
    replied_at: '2026-12-27T18:00:00Z', accepted: false };
  assert(ok(reply));
  assert(ok({ ...reply, initials: 'AB', accepted: true }));
  assert(!ok({ ...reply, distance_m: 730 }));
  assert(!ok({ ...reply, price_cents: 500001 }));
  for (const f of ['requests.neighbor-replies/success', 'requests.neighbor-replies/after-accept']) {
    const items = readJSON(`fixtures/${f}.json`).items;
    for (const i of items) assert.equal('initials' in i, i.accepted, f);
  }
});

test('flag-off 404 is stated on every neighbor route', () => {
  for (const [path, item] of Object.entries(contract.paths).filter(([p]) => p.includes('neighbor')))
    for (const op of Object.values(item)) assert(/plug\.neighbors\.enabled/.test(op.description ?? ''), path);
});

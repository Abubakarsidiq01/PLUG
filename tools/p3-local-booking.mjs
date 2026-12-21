// Run only against a disposable, empty local db API with requests and provider inbox on,
// supplier messaging off. node tools/p3-local-booking.mjs <server-log>
import assert from 'node:assert/strict';
import { randomUUID } from 'node:crypto';
import { readFileSync } from 'node:fs';
import { setTimeout as pause } from 'node:timers/promises';

const log = process.argv[2];
assert(log, 'Supply the local server log for request correlation');
const recovery = process.argv.includes('--recover');
const companion = process.argv.includes('--ios-customer');
const iosProvider = process.argv.includes('--ios-provider');
assert([recovery, companion, iosProvider].filter(Boolean).length <= 1, 'Select one booking scenario');
const roles = iosProvider ? ['customer'] : companion ? ['provider'] : recovery ? ['customer', 'provider', 'alternate'] : ['customer', 'provider'];
const trace = [];
const sessions = new Map();
async function call(role, path, body, expected = 200) {
  const method = body === undefined ? 'GET' : 'POST';
  const headers = { 'X-Request-Id': 'p3-' + randomUUID() };
  if (sessions.has(role)) headers.Authorization = 'Bearer ' + sessions.get(role);
  if (body) headers['Content-Type'] = 'application/json';
  if (body && path.startsWith('/requests')) headers['Idempotency-Key'] = randomUUID();
  const res = await fetch('http://127.0.0.1:18089/v1' + path, {
    method, headers, body: JSON.stringify(body), redirect: 'error', signal: AbortSignal.timeout(15000)
  });
  const route = path.replace(/(req|mat)_[\w-]+/g, ':id');
  const requestId = res.headers.get('x-request-id');
  trace.push({ role, method, route, status: res.status, requestId });
  assert.equal(res.status, expected, role + ' ' + route + ' returned ' + res.status);
  assert(requestId);
  if (expected !== 204) return res.json();
}
async function waitFor(label, read) {
  for (let attempt = 0; attempt < (companion || iosProvider ? 45 : 25); attempt++) {
    const result = await read();
    if (result) return result;
    await pause(companion || iosProvider ? 4000 : 1500);
  }
  throw Error('Timeout waiting for ' + label);
}

if (iosProvider) {
  // Wait for a fresh profile save from this run before creating the matching request.
  const offset = readFileSync(log, 'utf8').length;
  await waitFor('provider setup', async () =>
    readFileSync(log, 'utf8').slice(offset).includes('method=POST path=/v1/providers/skills status=200'));
}
try {
  for (const role of roles) {
    const session = await call(role, '/auth/guest', { consent_version: '2026-09-01' }, 201);
    assert(session.access_token);
    sessions.set(role, session.access_token);
  }
  assert(new Set(sessions.values()).size === roles.length);
  const location = { latitude: recovery ? 46 : 44, longitude: -101, precision: 'coarse' };
  for (const role of roles.filter(role => role !== 'customer')) await call(role, '/providers/skills', {
    skill_tags: ['barber'], base_location: location, travel_radius_m: 4828,
    availability: [{ days: 'every_day', from: '00:00', to: '24:00' }], time_zone: 'America/Chicago'
  });
  if (iosProvider) {
    const request = await call('customer', '/requests', {
      text: 'Barber under $30 in 24 hours', location: { ...location, latitude: 47 }
    }, 201);
    const path = '/requests/' + request.request_id;
    await waitFor('provider offer', async () => (await call('customer', path)).status === 'ranked');
    const { offers } = await call('customer', path + '/offers');
    assert.equal(offers.length, 1);
    assert.equal(offers[0].price_cents, 1250000);
    const selected = await call('customer', path + '/select', { offer_id: offers[0].offer_id });
    assert.equal(selected.reservation.status, 'pending');
    const result = await waitFor('iOS confirmation', async () => {
      const current = await call('customer', path);
      return current.status === 'confirmed' && current;
    });
    assert.equal(result.reservation.reservation_id, selected.reservation.reservation_id);
  } else if (companion) {
    const inbox = '/providers/me/inbox';
    const match = await waitFor('iOS customer', async () =>
      (await call('provider', inbox)).items.find(item => item.status === 'open' && item.budget_cents === 3000));
    const offer = await call('provider', '/requests/' + match.request_id + '/offers', {
      price_cents: 1250000, currency: 'USD', available_at: new Date(Date.now() + 1200000).toISOString()
    }, 201);
    await waitFor('iOS selection', async () => (await call('provider', inbox)).items.some(item =>
      item.match_id === match.match_id && item.offer?.offer_id === offer.offer_id && item.status === 'selected'));
    await pause(6000);
    const decision = await call('provider', inbox + '/' + match.match_id + '/reservation', { decision: 'confirm' });
    assert.equal(decision.status, 'confirmed');
  } else {
    const request = await call('customer', '/requests', { text: 'Barber under $35 in 30 minutes', location }, 201);
    const path = '/requests/' + request.request_id;
    const inbox = '/providers/me/inbox';
    const bids = [];
    for (const role of roles.slice(1)) {
      const match = await waitFor('provider match', async () =>
        (await call(role, inbox)).items.find(item => item.request_id === request.request_id && item.status === 'open'));
      const offer = await call(role, path + '/offers', {
        price_cents: 3000 + bids.length * 100, currency: 'USD', available_at: new Date(Date.now() + 1200000).toISOString()
      }, 201);
      bids.push({ role, match, offer });
    }
    await waitFor('ranked offer', async () => (await call('customer', path)).status === 'ranked');
    const booking = (match) => inbox + '/' + match.match_id + '/reservation';
    for (const {role, match, offer} of bids) {
      const list = await call('customer', path + '/offers');
      assert(list.offers.some(item => item.offer_id === offer.offer_id));
      if (role === 'alternate') assert(!list.offers.some(item => item.offer_id === bids[0].offer.offer_id));
      const selected = await call('customer', path + '/select', { offer_id: offer.offer_id });
      assert.equal(selected.status, 'user_selected');
      assert.equal(selected.reservation.status, 'pending');
      assert.equal((await call('customer', path)).reservation.status, 'pending');
      if (recovery && role === 'provider') {
        await call(role, booking(match), { decision: 'release' });
        const reopened = await call('customer', path);
        assert.equal(reopened.status, 'ranked');
        assert.equal(reopened.reservation.status, 'released');
        continue;
      }
      const confirmed = await call(role, booking(match), { decision: 'confirm' });
      assert.equal(confirmed.status, 'confirmed');
      assert.equal((await call('customer', path)).status, 'confirmed');
    }
  }
} finally {
  for (const role of sessions.keys()) await call(role, '/auth/logout', {}, 204);
}
await pause(300);
const records = readFileSync(log, 'utf8');
assert(trace.every(row => records.includes(row.requestId)), 'Missing request IDs in server log');
console.log(JSON.stringify({ environment: 'local PostGIS, synthetic guests, SMS off', time: new Date(),
  checks: iosProvider ? ['iOS provider saved', 'offer received', 'selected', 'pending', 'iOS confirmed', 'customer signed out']
    : companion ? ['matched', 'offered', 'selected by iOS', 'provider confirmed', 'provider signed out'] : ['matched', 'offered', 'ranked', 'pending after reload', ...(recovery ? ['released', 'alternate selected'] : []), 'provider confirmed', 'customer confirmed', 'sessions revoked'],
  correlated: trace.length, trace }, null, 2));

// Run only against the dedicated loopback pilot with the synthetic plc_pilot place.
import { randomUUID } from 'node:crypto';
import assert from 'node:assert/strict';

const base = 'http://127.0.0.1:18089/v1';
const headers = { 'Content-Type': 'application/json' };
async function post(path, body, key = randomUUID()) {
  return fetch(base + path, {
    method: 'POST', headers: { ...headers, 'Idempotency-Key': key },
    body: JSON.stringify(body),
  });
}

const auth = await post('/auth/guest', { consent_version: '2026-09-01' });
assert.equal(auth.status, 201);
headers.Authorization = 'Bearer ' + (await auth.json()).access_token;
const start = (topic, key) => post('/live-checks', { place_id: 'plc_pilot', topic }, key);
try {
  const key = randomUUID();
  const replays = await Promise.all(Array.from({ length: 4 }, () => start('open', key)));
  const ids = new Set();
  for (const response of replays) {
    assert.equal(response.status, 201);
    ids.add((await response.json()).check_id);
  }
  assert.equal(ids.size, 1);
  const stop = await post('/live-checks/' + [...ids][0] + '/stop');
  assert.equal(stop.status, 200);
  const results = await Promise.all(['open', 'line', 'parking', 'busy'].map(topic => start(topic)));
  assert.deepEqual(results.map(r => r.status).sort(), [201, 201, 201, 429]);
  const wait = Number(results.find(r => r.status === 429).headers.get('retry-after'));
  assert(wait > 0 && wait <= 3600);
  assert.equal((await start('open', key)).status, 201);
  for (const response of results.filter(r => r.ok)) {
    const check = await response.json();
    assert.equal((await post('/live-checks/' + check.check_id + '/stop')).status, 200);
  }
  console.log('Concurrent retries shared one check. Three remaining slots admitted. Fifth limited.');
} finally {
  await post('/auth/logout');
}

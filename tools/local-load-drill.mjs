// Only a fresh isolated API. No command line target or external dependency credentials.
import { execFileSync } from 'node:child_process';
import { randomUUID } from 'node:crypto';
import assert from 'node:assert/strict';
import { setTimeout as pause } from 'node:timers/promises';
import { api, cleanup, database, docker, start } from './disposable-api.mjs';

const guest = async () => (await api('auth/guest', null, { consent_version: '2026-09-01' })).access_token;
const location = { latitude: 47, longitude: -101, precision: 'coarse' };
const body = JSON.stringify({ text: 'Barber under $35 in 24 hours', location });
const duration = 300000;

async function exercise(users) {
  const id = await database();
  const origin = await start(id, 'plug', undefined, true);
  // Keep below the shared loopback read budget during setup.
  for (let n = 0; n < 30; n++) {
    await api('providers/skills', await guest(), { skill_tags: ['barber'], base_location: location,
      travel_radius_m: 4828, availability: [{ days: 'every_day', from: '00:00', to: '24:00' }],
      time_zone: 'America/Chicago' }, 200);
  }
  const sessions = [];
  for (let n = 0; n < users; n++) sessions.push(await guest());
  const stats = {};
  const startTime = performance.now();
  const endTime = startTime + duration;
  await Promise.all(sessions.map(async (token, i) => {
    let request;
    let nextAttempt = startTime + i * 100;
    await pause(i * 100);
    for (let n = 0; performance.now() < endTime; n++) {
      const create = performance.now() >= nextAttempt;
      const route = create ? 'requests' : request && n % 4 === 0 ? 'requests/' + request : 'me';
      const group = create ? 'create' : route === 'me' ? 'session' : 'poll';
      const samples = stats[group] ??= { accepted: [], limited: 0, errors: 0 };
      const headers = { Authorization: 'Bearer ' + token, 'X-Request-Id': randomUUID() };
      if (create) {
        headers['Content-Type'] = 'application/json';
        headers['Idempotency-Key'] = randomUUID();
        nextAttempt += 60000;
      }
      const started = performance.now();
      try {
        const response = await fetch(origin + '/v1/' + route, { method: create ? 'POST' : 'GET',
          headers, body: create ? body : undefined, redirect: 'error', signal: AbortSignal.timeout(10000) });
        const data = await response.json();
        if (response.status === 429 && data.error?.code === 'rate_limited' && Number(response.headers.get('retry-after')) > 0) {
          samples.limited++;
        } else if (response.status === (create ? 201 : 200) &&
                   (group === 'session' ? data.account?.user_id : create ? data.request_id : data.request_id === request)) {
          samples.accepted.push(performance.now() - started);
          if (create) request = data.request_id;
        } else samples.errors++;
      } catch { samples.errors++; }
      await pause(Math.min(2000, Math.max(0, endTime - performance.now())));
    }
  }));
  for (const sample of Object.values(stats)) {
    const values = sample.accepted.sort((a, b) => a - b);
    sample.p95Ms = values.length ? Math.ceil(values[Math.ceil(values.length * 0.95) - 1]) : null;
    sample.accepted = values.length;
  }
  await pause(5000);
  const [providerPeak, fanoutPeak, unprocessed] = docker('exec', id, 'psql', '-U', 'plug', '-d', 'plug',
    '-At', '-v', 'ON_ERROR_STOP=1', '-c', `SELECT
      (SELECT coalesce(max(n),0) FROM (SELECT count(*) n FROM request_matches GROUP BY provider_id) p),
      (SELECT coalesce(max(n),0) FROM (SELECT count(*) n FROM request_matches GROUP BY request_id) r),
      (SELECT count(*) FROM requests WHERE status='submitted')`).toString().trim().split('|').map(Number);
  console.log(JSON.stringify({ users, seconds: duration / 1000, providers: 30, stats, providerPeak, fanoutPeak, unprocessed }));
  assert(providerPeak > 0 && providerPeak <= 4 && fanoutPeak <= 14);
  assert.equal(unprocessed, 0);
  for (const sample of Object.values(stats)) assert(sample.accepted > 0 && sample.errors === 0);
}

execFileSync('./backend/dev', ['bootJar'], { stdio: 'inherit' });
for (const users of [20, 60]) {
  try { await exercise(users); } finally { await cleanup(); }
}

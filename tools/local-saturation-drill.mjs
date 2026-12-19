// Exercise the real API pool against a disposable database only.
import assert from 'node:assert/strict';
import { execFileSync } from 'node:child_process';
import { setTimeout as pause } from 'node:timers/promises';
import { api, cleanup, database, docker, start } from './disposable-api.mjs';

execFileSync('./backend/dev', ['bootJar'], { stdio: 'inherit' });
try {
  const id = await database();
  const origin = await start(id);
  const { access_token: token } = await api('auth/guest', null, { consent_version: '2026-09-01' });
  const sql = query => docker('exec', id, 'psql', '-U', 'plug', '-Atc', query).toString().trim();
  const before = sql("SELECT deadlocks FROM pg_stat_database WHERE datname='plug'");
  // Block only the synthetic sessions table. PostgreSQL releases this lock automatically.
  docker('exec', '-d', id, 'psql', '-U', 'plug', '-c',
    'BEGIN; LOCK TABLE sessions IN ACCESS EXCLUSIVE MODE; SELECT pg_sleep(8); ROLLBACK;');
  async function waitForLocks(mode, granted, count) {
    for (let i = 0; i < 20; i++) {
      if (Number(sql(`SELECT count(*) FROM pg_locks WHERE relation='sessions'::regclass AND granted=${granted} ${mode}`)) >= count) return;
      await pause(50);
    }
    throw new Error('Expected database contention did not occur');
  }
  await waitForLocks("AND mode='AccessExclusiveLock'", true, 1);
  async function read() {
    const startTime = performance.now();
    const res = await fetch(origin + '/v1/me', { headers: { Authorization: 'Bearer ' + token },
      redirect: 'error', signal: AbortSignal.timeout(10000) });
    const data = await res.text();
    assert(!data.includes(token) && !/SQLException|Hikari|SELECT |jdbc:/i.test(data));
    assert.equal(res.headers.get('www-authenticate'), null);
    assert.equal(JSON.parse(data).error.code, 'internal_error');
    return { status: res.status, ms: Math.round(performance.now() - startTime) };
  }
  const pending = Array.from({ length: 10 }, read);
  await waitForLocks('', false, 10);
  const overflow = read();
  const health = await fetch(origin + '/health', { signal: AbortSignal.timeout(2000) });
  const blocked = await Promise.all(pending);
  const excess = await overflow;
  console.log(JSON.stringify({ health: health.status, blocked, excess }));
  assert.equal(health.status, 200);
  assert(blocked.every(r => r.status === 500 && r.ms >= 4500 && r.ms < 7500));
  assert(excess.status === 500 && excess.ms >= 2500 && excess.ms < 4500);
  await pause(3500);
  assert((await api('me', token)).account.user_id);
  assert.equal(sql("SELECT deadlocks FROM pg_stat_database WHERE datname='plug'"), before);
  console.log('Authenticated read recovered. No additional deadlocks.');
} finally {
  await cleanup();
}

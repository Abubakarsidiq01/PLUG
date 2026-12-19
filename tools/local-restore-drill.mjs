// Run from the repo root. Only creates local disposable databases.
import assert from 'node:assert/strict';
import { execFileSync } from 'node:child_process';
import { api, cleanup, database, docker, start, stop } from './disposable-api.mjs';

function snapshot(id, name = 'plug') {
  return docker('exec', id, 'psql', '-U', 'plug', '-d', name, '-At', '-v', 'ON_ERROR_STOP=1', '-c',
    `SELECT (SELECT count(*) FROM users), (SELECT count(*) FROM requests),
      (SELECT count(*) FROM sessions), count(*), max(id),
      (SELECT request_id FROM audit_events ORDER BY id DESC LIMIT 1) FROM audit_events`).toString().trim();
}

try {
  execFileSync('./backend/dev', ['bootJar'], { stdio: 'inherit' });
  const source = await database();
  await start(source);
  const guest = () => api('auth/guest', null, { consent_version: '2026-09-01' });
  const session = await guest();
  const request = await api('requests', session.access_token, {
    text: 'Barber under $35 in 24 hours', location: { latitude: 47, longitude: -101, precision: 'coarse' },
  });
  assert.equal(request.status, 'submitted');
  const baseline = snapshot(source);
  assert(Number(baseline.split('|')[3]) > 0);
  const snapshotStart = performance.now();
  const dump = docker('exec', source, 'pg_dump', '-Fc', '-U', 'plug', 'plug');
  await guest(); // A known post-backup write must be absent after restore.
  assert.notEqual(snapshot(source), baseline);
  const incident = performance.now();
  await stop();
  const target = await database();
  // The image preinstalls tiger and PostGIS in plug. Restore into a pristine template instead.
  docker('exec', target, 'createdb', '-U', 'plug', '-T', 'template0', 'restored');
  execFileSync('docker', ['exec', '-i', target, 'pg_restore', '--exit-on-error', '--no-owner', '-U', 'plug',
    '-d', 'restored'], { input: dump, timeout: 90000 });
  assert.equal(snapshot(target, 'restored'), baseline);
  await start(target, 'restored');
  const restored = await api('requests/' + request.request_id, session.access_token);
  assert.equal(restored.request_id, request.request_id);
  assert.equal(restored.status, request.status);
  console.log(JSON.stringify({ scope: 'local synthetic restore', snapshotAgeUpperBoundMs: Math.ceil(incident - snapshotStart),
    recoveryMs: Math.ceil(performance.now() - incident), verified: ['row counts', 'latest audit reference',
      'post-backup write excluded', 'authenticated request read'] }));
} finally {
  await cleanup();
}

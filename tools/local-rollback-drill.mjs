// Local upgrade, binary rollback and roll-forward on a single disposable PostGIS database.
// The previous version is pinned to the merged V30 release candidate, never supplied by a caller.
import assert from 'node:assert/strict';
import { execFileSync } from 'node:child_process';
import { copyFileSync, mkdtempSync, readdirSync, rmSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join, resolve } from 'node:path';
import { api, cleanup, database, docker, start, stop } from './disposable-api.mjs';

const previous = '5d92d07794274dde59d256fa4819b3cb16c188cf';
const jar = 'backend/build/libs/plug-api-0.0.1-SNAPSHOT.jar';
const temp = mkdtempSync(join(tmpdir(), 'plug-rollback-'));
try {
  const source = execFileSync('git', ['archive', previous, 'backend', 'contracts'], { maxBuffer: 64 * 1024 * 1024 });
  execFileSync('tar', ['-xf', '-', '-C', temp], { input: source });
  execFileSync('./backend/dev', ['bootJar'], { stdio: 'inherit' });
  const current = join(temp, 'current.jar');
  copyFileSync(jar, current);
  const env = { ...process.env, GRADLE_USER_HOME: process.env.GRADLE_USER_HOME || resolve('.tools/gradle-home') };
  if (!env.JAVA_HOME && process.platform === 'darwin') {
    const jdk = readdirSync('.tools').find(name => name.startsWith('jdk-21') && !name.endsWith('.gz'));
    if (jdk) env.JAVA_HOME = resolve('.tools', jdk, 'Contents/Home');
  }
  execFileSync('./backend/dev', ['bootJar', '--offline'], { cwd: temp, env, stdio: 'inherit' });
  const old = join(temp, jar);
  const db = await database();
  const boot = archive => start(db, 'plug', undefined, false, archive);
  await boot(old);
  const { access_token: token } = await api('auth/guest', null, { consent_version: '2026-09-01' });
  const create = () => api('requests', token, {
    text: 'Barber under $35 in 24 hours', location: { latitude: 47, longitude: -101, precision: 'coarse' },
  });
  async function verify(request) {
    const result = await api('requests/' + request.request_id, token);
    assert.equal(result.request_id, request.request_id);
    assert.equal(result.status, 'submitted');
  }
  const first = await create();
  await stop();
  await boot(current);
  await api('me/consent', token, { version: '2026-12-28' }, 200);
  await verify(first);
  const second = await create();
  await stop();
  const started = performance.now();
  await boot(old);
  await verify(second);
  const third = await create();
  const rollbackMs = Math.ceil(performance.now() - started);
  await stop();
  await boot(current);
  for (const request of [first, second, third]) await verify(request);
  const migration = docker('exec', db, 'psql', '-U', 'plug', '-Atc',
    'SELECT version FROM flyway_schema_history WHERE success ORDER BY installed_rank DESC LIMIT 1').toString().trim();
  assert(Number(migration) >= 31);
  console.log(JSON.stringify({ previous, migration, rollbackMs, verifiedRequests: 3 }));
} finally {
  try { await cleanup(); } finally { rmSync(temp, { recursive: true, force: true }); }
}

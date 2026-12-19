// Isolated test harness. Never load a configured API endpoint, staff account or database.
import assert from 'node:assert/strict';
import { execFileSync, spawn } from 'node:child_process';
import { randomUUID } from 'node:crypto';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { copyFileSync, existsSync, mkdtempSync, readdirSync, rmSync } from 'node:fs';
import { once } from 'node:events';
import { setTimeout as pause } from 'node:timers/promises';

const docker = (...args) => execFileSync('docker', args, { timeout: 90000, maxBuffer: 32 * 1024 * 1024 });
const databases = [];
const password = randomUUID();
const pepper = randomUUID();
const jdk = existsSync('.tools') && readdirSync('.tools').find(name => name.startsWith('jdk-21') &&
  existsSync('.tools/' + name + '/Contents/Home/bin/java'));
const java = jdk ? '.tools/' + jdk + '/Contents/Home/bin/java' : 'java';
let artifactDir;
let server;
let origin;

async function database() {
  const id = docker('run', '--detach', '--rm', '--platform', 'linux/amd64', '--tmpfs', '/var/lib/postgresql/data',
    '-e', 'POSTGRES_DB=plug', '-e', 'POSTGRES_USER=plug', '-e', 'POSTGRES_PASSWORD=' + password,
    '-p', '127.0.0.1::5432', 'postgis/postgis:16-3.5').toString().trim();
  databases.push(id);
  for (let n = 0; n < 60; n++) {
    try {
      docker('exec', id, 'pg_isready', '-h', '127.0.0.1', '-U', 'plug', '-d', 'plug');
      return id;
    } catch { await pause(1000); }
  }
  throw new Error('Disposable database did not start');
}

async function start(id, name = 'plug', mailbox, worker = false, archive) {
  const port = Number(docker('port', id, '5432').toString().trim().split(':').at(-1));
  assert(Number.isInteger(port) && port > 0);
  // A later Gradle bootJar can replace the archive while the JVM still loads classes.
  if (!artifactDir) {
    artifactDir = mkdtempSync(join(tmpdir(), 'plug-drill-'));
    archive ??= 'backend/build/libs/plug-api-0.0.1-SNAPSHOT.jar';
  }
  if (archive) copyFileSync(archive, join(artifactDir, 'api.jar'));
  server = spawn(java, ['-jar', join(artifactDir, 'api.jar'), '--spring.profiles.active=db',
    '--server.port=0', '--plug.requests-v2.worker-enabled=' + worker,
    ...(mailbox ? ['--plug.staff.development-mail-file=' + mailbox] : [])], {
    env: { PATH: process.env.PATH, HOME: process.env.HOME, PLUG_BIND_ADDRESS: '127.0.0.1',
      PLUG_DATABASE_URL: 'jdbc:postgresql://127.0.0.1:' + port + '/' + name, PLUG_DATABASE_USER: 'plug',
      PLUG_DATABASE_PASSWORD: password, PLUG_IDENTITY_PEPPER: pepper, PLUG_REQUESTS_V2_ENABLED: 'true',
      ...(mailbox ? { PLUG_STAFF_OWNER_EMAIL: 'owner@example.com', PLUG_STAFF_MAIL_DELIVERY: 'development',
        PLUG_REQUEST_RECOVERY_ENABLED: 'true' } : {}),
      PLUG_PROVIDER_INBOX_ENABLED: 'true', PLUG_SUPPLIER_MESSAGING_ENABLED: 'false', PLUG_IDENTITY_PHONE_DELIVERY: 'none' },
    stdio: ['ignore', 'pipe', 'inherit'],
  });
  let buffer = '';
  server.stdout.on('data', chunk => { buffer = (buffer + chunk).slice(-16384); });
  for (let n = 0; n < 120; n++) {
    if (server.exitCode !== null) throw new Error('Local server exited during startup');
    const match = buffer.match(/Tomcat started on port (\d+)/);
    if (match) {
      origin = 'http://127.0.0.1:' + match[1];
      if ((await fetch(origin + '/health', { signal: AbortSignal.timeout(3000) })).ok) return origin;
    }
    await pause(500);
  }
  throw new Error('Local server startup timed out');
}

async function stop() {
  if (!server || server.exitCode !== null || server.signalCode !== null) return;
  const ended = once(server, 'exit');
  server.kill();
  const timer = setTimeout(() => server.kill('SIGKILL'), 15000);
  try { await ended; } finally { clearTimeout(timer); }
}

async function api(path, token, body, expected = body ? 201 : 200) {
  const headers = { 'X-Request-Id': randomUUID() };
  if (token) headers.Authorization = 'Bearer ' + token;
  if (body) Object.assign(headers, { 'Content-Type': 'application/json', 'Idempotency-Key': randomUUID() });
  const res = await fetch(origin + '/v1/' + path, { method: body ? 'POST' : 'GET', headers,
    body: JSON.stringify(body), redirect: 'error', signal: AbortSignal.timeout(10000) });
  assert.equal(res.status, expected, 'Unexpected HTTP status ' + res.status);
  if (res.status !== 204) return res.json();
}

async function cleanup() {
  await stop();
  if (artifactDir) rmSync(artifactDir, { recursive: true, force: true });
  for (const id of databases.splice(0)) docker('stop', id);
  artifactDir = undefined;
  server = undefined;
}

export { api, cleanup, database, docker, start, stop };

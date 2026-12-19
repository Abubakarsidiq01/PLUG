// Run after the web production build. No staging endpoints, real mail or database edits.
import assert from 'node:assert/strict';
import { randomUUID } from 'node:crypto';
import { execFileSync, spawn } from 'node:child_process';
import { mkdtempSync, readFileSync, rmSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { createRequire } from 'node:module';
import { setTimeout as pause } from 'node:timers/promises';
import { api, cleanup, database, start } from './disposable-api.mjs';

const requireWeb = createRequire(new URL('../web/package.json', import.meta.url));
const { chromium } = requireWeb('@playwright/test');
const temp = mkdtempSync(join(tmpdir(), 'plug-recovery-'));
const mailbox = join(temp, 'mail');
const site = 'http://127.0.0.1:3187';
const password = randomUUID();
let web;
let browser;

function latest(pattern) {
  const value = Array.from(readFileSync(mailbox, 'utf8').matchAll(pattern)).at(-1);
  assert(value, 'Expected a development mail message');
  return value[1];
}

async function login(email) {
  const page = await browser.newPage();
  page.setDefaultTimeout(12000);
  await page.goto(site + '/admin/login');
  await page.getByLabel('Email').fill(email);
  await page.getByLabel('Password').fill(password);
  await page.getByRole('button', { name: 'Continue' }).click();
  const field = page.getByLabel('Six-digit code');
  await field.waitFor();
  await field.fill(latest(/sign-in code: (\d{6})/g));
  await page.getByRole('button', { name: 'Sign in' }).click();
  await page.waitForURL(site + '/admin');
  return page;
}

try {
  execFileSync('./backend/dev', ['bootJar'], { stdio: 'inherit' });
  const origin = await start(await database(), 'plug', mailbox);
  web = spawn(process.execPath, [requireWeb.resolve('next/dist/bin/next'), 'start', '--hostname', '127.0.0.1', '--port', '3187'], {
    cwd: 'web', env: { PATH: process.env.PATH, HOME: process.env.HOME, PLUG_API_URL: origin,
      PLUG_REQUEST_RECOVERY_ENABLED: 'true', NEXT_TELEMETRY_DISABLED: '1' },
    stdio: ['ignore', 'pipe', 'inherit'],
  });
  let ready = false;
  web.stdout.on('data', chunk => { if (/ready in/i.test(String(chunk))) ready = true; });
  for (let n = 0; n < 100 && !ready && web.exitCode === null; n++) await pause(100);
  assert(ready && web.exitCode === null, 'Local web server failed to start');
  const accept = () => api('staff/invites/accept', null, { invite_token: latest(/token=(sti_[\w-]+)/g), password }, 204);
  await accept();
  const guest = () => api('auth/guest', null, { consent_version: '2026-09-01' });
  const customer = await guest();
  const provider = await guest();
  const location = { latitude: 47, longitude: -101, precision: 'coarse' };
  await api('providers/skills', provider.access_token, { skill_tags: ['barber'], base_location: location,
    travel_radius_m: 4828, availability: [{ days: 'every_day', from: '00:00', to: '24:00' }],
    time_zone: 'America/Chicago' }, 200);
  const request = await api('requests', customer.access_token, { text: 'Barber under $35 in 24 hours', location });
  assert.equal(request.status, 'submitted');
  const created = performance.now();
  browser = await chromium.launch();
  const owner = await login('owner@example.com');
  await owner.getByRole('link', { name: 'Staff', exact: true }).click();
  await owner.getByLabel('Email').fill('reader@example.com');
  await owner.getByRole('button', { name: 'Send invitation' }).click();
  await owner.getByText(/Invitation sent/).waitFor();
  await accept();
  const reader = await login('reader@example.com');
  await pause(Math.max(0, 31000 - (performance.now() - created)));
  await reader.goto(site + '/admin/recovery');
  await reader.getByText('An owner account is required.').waitFor();
  assert.equal(await reader.getByText(request.request_id).count(), 0);
  await owner.goto(site + '/admin/recovery');
  await owner.getByRole('heading', { name: request.request_id }).waitFor();
  await owner.getByLabel('Retry routing for this request').check();
  const reason = 'Local drill with routing worker paused';
  await owner.getByLabel('Reason for the audit record').fill(reason);
  await owner.getByRole('button', { name: 'Email approval token' }).click();
  const proof = owner.getByLabel('Approval token', { exact: true });
  await proof.waitFor();
  await proof.fill(latest(/Approval token: (recovery_[\w-]+)/g));
  await owner.getByRole('button', { name: 'Retry routing' }).click();
  await owner.getByText('Routing retry recorded.').waitFor();
  await owner.getByText(reason, { exact: true }).waitFor();
  const transition = await owner.getByText(/submitted → routed · usr_/).innerText();
  const event = await owner.getByText(/^evt_/).innerText();
  const trace = await owner.getByText(/^Trace /).innerText();
  await owner.getByRole('link', { name: 'Refresh stalled requests' }).click();
  await owner.getByText('No stalled requests are eligible for a retry.').waitFor();
  assert.equal((await api('requests/' + request.request_id, customer.access_token)).status, 'routed');
  const inbox = await api('providers/me/inbox', provider.access_token);
  assert.equal(inbox.items.filter(item => item.request_id === request.request_id).length, 1);
  console.log(JSON.stringify({ scope: 'disposable local API and console', reader: 'denied', transition, event, trace,
    reason, invitations: 1 }));
} finally {
  await browser?.close();
  web?.kill();
  await cleanup();
  rmSync(temp, { recursive: true, force: true });
}

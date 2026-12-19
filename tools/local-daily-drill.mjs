// No external target, credentials, messages, or database mutations outside the API.
import assert from 'node:assert/strict';
import { execFileSync } from 'node:child_process';
import { readFileSync } from 'node:fs';
import { setTimeout as pause } from 'node:timers/promises';
import { api, cleanup, database, docker, start } from './disposable-api.mjs';
import { review, placeReview } from './daily-review.mjs';

const query = readFileSync(new URL('../infra/scripts/daily-review.sql', import.meta.url), 'utf8');
async function until(read) {
  for (let i = 0; i < 24; i++) {
    const result = await read();
    if (result) return result;
    await pause(750);
  }
  throw new Error('No expected worker transition in 18 seconds');
}

try {
  execFileSync('./backend/dev', ['bootJar'], { stdio: 'inherit' });
  const id = await database();
  await start(id, 'plug', undefined, true);
  const read = sql => JSON.parse(docker('exec', id, 'psql', '-XqAt', '-U', 'plug',
    '-v', 'ON_ERROR_STOP=1', '-c', "BEGIN READ ONLY; SET LOCAL statement_timeout='5s'; SET LOCAL TIME ZONE 'UTC'; " + sql + ' COMMIT;').toString());
  const report = (sql = query) => review(read(sql));
  const weekly = readFileSync(new URL('../infra/scripts/weekly-consent.sql', import.meta.url), 'utf8');
  const consent = read(weekly);
  assert.equal(consent.suppliers, 0);
  const example = weekly.replace('WITH latest AS', `WITH
    suppliers(id,phone_hash,consent_state,consent_version,verification_status) AS
      (VALUES ('a','x','revoked','v1','verified'),('b','y','granted','v1','verified')),
    supplier_consent_events(supplier_id,state,version,id,occurred_at,source) AS
      (VALUES ('a','granted','v1',1,now()-interval '2 hours','web_form'),
              ('a','revoked','v1',2,now()-interval '1 hour','sms_keyword')),
    sms_suppressions(phone_hash,state,paused_until) AS (VALUES ('z','revoked',NULL::timestamptz)),
    sms_outbox(supplier_id,template,status) AS (VALUES ('a','outreach','queued'),('a','stop_confirm','queued')),
    latest AS`);
  assert.deepEqual(read(example), { suppliers: 2, consent_mismatches: 1, revocation_mismatches: 1,
    weekly_stop_events: 1, queued_outreach_for_review: 1 });
  assert.equal(read(example.replace("'z','revoked'", "'x','revoked'")).revocation_mismatches, 0);
  const supply = report(query.replace('WITH period AS', `WITH
    request_matches(channel,provider_id,supplier_id,notified_at,replied_at,declined_at,silence_checked_at,safety_closed) AS
      (VALUES ('app','p',NULL::text,now()-interval '10 minutes',NULL::timestamptz,NULL::timestamptz,now(),false),
              ('app','p',NULL,now()-interval '8 minutes',now(),NULL,NULL,false),
              ('sms',NULL,'s',now()-interval '9 minutes',NULL,NULL,now(),false),
              ('app','q',NULL,now()-interval '9 minutes',NULL,NULL,now(),true)),
    period AS`));
  assert.equal(supply.providers_matched, 2);
  assert.equal(supply.providers_replied, 1);
  assert.equal(supply.providers_silent, 1);
  const empty = report();
  assert.equal(empty.requests, 0);
  assert.equal(empty.supplier_response_rate, null);
  assert.equal(empty.median_first_offer_seconds, null);
  // Shadow only within this read-only statement. No fabricated booking is persisted.
  const sample = (count, owner) => report(query.replace('WITH period AS', `WITH
    requests AS (SELECT n AS id, 'completed' AS status, now()-interval '5 hours' AS created_at
      FROM generate_series(1,${count}) AS n),
    request_offers AS (SELECT id, id AS request_id, 'confirmed' AS truth_label, 'portal' AS source,
      created_at + interval '1 minute' AS observed_at, created_at + interval '30 minutes' AS available_at,
      'provider' AS provider_id, NULL::text AS supplier_id FROM requests),
    request_reservations AS (SELECT id AS request_id, id AS offer_id, 'confirmed' AS status,
      '${owner}' AS provider_id, created_at + interval '2 minutes' AS created_at,
      created_at + interval '3 minutes' AS confirmed_at, created_at + interval '12 minutes' AS confirm_by
      FROM requests), period AS`));
  const consistent = sample(12, 'provider');
  assert.equal(consistent.completed_sample_size, 10);
  assert.equal(consistent.state_review, 'verify_with_participants');
  assert.equal(consistent.median_first_offer_seconds, 60);
  assert.equal(consistent.verified_fulfilment_rate, null);
  const inconsistent = sample(1, 'unrelated');
  assert.equal(inconsistent.state_mismatches, 1);
  assert.equal(inconsistent.state_review, 'investigate_p1');
  assert.equal(report().requests, 0);
  const guest = async () => (await api('auth/guest', null, { consent_version: '2026-09-01' })).access_token;
  const customer = await guest();
  const provider = await guest();
  assert.notEqual(customer, provider);
  const location = { latitude: 44, longitude: -101, precision: 'coarse' };
  await api('providers/skills', provider, { skill_tags: ['barber'], base_location: location,
    travel_radius_m: 4828, availability: [{ days: 'every_day', from: '00:00', to: '24:00' }],
    time_zone: 'America/Chicago' }, 200);
  const request = await api('requests', customer, { text: 'Barber under $35 in 30 minutes', location });
  const path = 'requests/' + request.request_id;
  const inbox = 'providers/me/inbox';
  const match = await until(async () => (await api(inbox, provider)).items.find(x => x.request_id === request.request_id));
  assert.equal(report().supplier_response_rate, 0);
  assert.equal(report().providers_waiting, 1);
  const offer = await api(path + '/offers', provider, {
    price_cents: 3000, currency: 'USD', available_at: new Date(Date.now() + 1200000).toISOString(),
  });
  await until(async () => (await api(path, customer)).status === 'ranked');
  assert((await api(path + '/offers', customer)).offers.some(x => x.offer_id === offer.offer_id));
  const chosen = await api(path + '/select', customer, { offer_id: offer.offer_id }, 200);
  assert.equal(chosen.reservation.status, 'pending');
  await api(inbox + '/' + match.match_id + '/reservation', provider, { decision: 'confirm' }, 200);
  assert.equal((await api(path, customer)).status, 'confirmed');
  const { place_question: question } = await api('asks', customer, {
    text: 'How long is the line at Walmart on Ben White?', location, time_zone: 'America/Chicago',
  });
  const places = placeReview([{ id: question.question_id, status: question.status }]);
  assert.equal(places.unknown_rate, 1);
  const result = report();
  assert.equal(result.providers_replied, 1);
  assert.equal(result.providers_waiting, 0);
  assert.equal(result.requests, 1);
  assert.equal(result.invitations, 1);
  assert.equal(result.verified_offers, 1);
  assert.equal(result.supplier_response_rate, 1);
  assert(Number.isFinite(result.median_first_offer_seconds));
  assert.equal(result.recorded_completions, 0);
  assert.equal(result.verified_fulfilment_rate, null);
  assert.equal(result.state_review, 'no_sample');
  console.log(JSON.stringify({ scope: 'disposable local booking', consent, places, ...result }));
} finally {
  await cleanup();
}

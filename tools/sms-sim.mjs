#!/usr/bin/env node
// Plays Twilio against PLUG's webhooks (P3.S3), for delivery=simulator on a local backend.
//
//   node tools/sms-sim.mjs inbound <phone> <text>                a supplier's reply, e.g. +12125550177 STOP
//   node tools/sms-sim.mjs status <sid> <status> [errorCode]     a delivery status, e.g. SM... undelivered 21610
//
// Signs each request the way Twilio does (HMAC-SHA1 with PLUG_SMS_AUTH_TOKEN over
// PLUG_PUBLIC_WEBHOOK_URL + the route + the sorted form parameters) and POSTs it to that same URL.
// Needs PLUG_PUBLIC_WEBHOOK_URL, PLUG_SMS_AUTH_TOKEN, PLUG_SMS_ACCOUNT_SID and, for inbound,
// PLUG_SMS_FROM_NUMBER. Prints the HTTP status only; never the token, the number or the text.
import { createHmac, randomBytes } from 'node:crypto';

const base = (process.env.PLUG_PUBLIC_WEBHOOK_URL || '').replace(/\/+$/, '');
const token = process.env.PLUG_SMS_AUTH_TOKEN || '';
const account = process.env.PLUG_SMS_ACCOUNT_SID || '';

function sign(url, form) {
  let data = url;
  for (const name of Object.keys(form).sort()) data += name + form[name];
  return createHmac('sha1', token).update(data, 'utf8').digest('base64');
}

async function post(path, form) {
  const url = base + path;
  const response = await fetch(url, {
    method: 'POST',
    headers: { 'Content-Type': 'application/x-www-form-urlencoded', 'X-Twilio-Signature': sign(url, form) },
    body: new URLSearchParams(form).toString(),
  });
  console.log(response.status);
}

const [command, ...args] = process.argv.slice(2);
try {
  if (!base || !token || !account) throw new Error('Set PLUG_PUBLIC_WEBHOOK_URL, PLUG_SMS_AUTH_TOKEN and PLUG_SMS_ACCOUNT_SID.');
  const sid = 'SM' + randomBytes(16).toString('hex');
  switch (command) {
    case 'inbound': {
      const [from, ...words] = args;
      if (!from || !process.env.PLUG_SMS_FROM_NUMBER) throw new Error('Usage: inbound <phone> <text>, with PLUG_SMS_FROM_NUMBER set.');
      await post('/v1/webhooks/twilio/inbound', { MessageSid: sid, AccountSid: account, From: from,
        To: process.env.PLUG_SMS_FROM_NUMBER, Body: words.join(' '), NumMedia: '0' });
      break;
    }
    case 'status': {
      const [messageSid, status, errorCode] = args;
      if (!messageSid || !status) throw new Error('Usage: status <sid> <status> [errorCode]');
      const form = { MessageSid: messageSid, AccountSid: account, MessageStatus: status };
      if (errorCode) form.ErrorCode = errorCode;
      await post('/v1/webhooks/twilio/status', form);
      break;
    }
    default:
      throw new Error('Usage: node tools/sms-sim.mjs inbound <phone> <text> | status <sid> <status> [errorCode]');
  }
} catch (error) {
  console.error(error.message);
  process.exitCode = 1;
}

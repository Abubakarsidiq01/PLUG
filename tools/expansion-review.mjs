// Evidence completeness only. This cannot sign G7 or authorize deployment.
import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';
import { pathToFileURL } from 'node:url';

const day = 86400000;
const date = time => new Date(time).toISOString().slice(0, 10);
export function expansionReview(rows, now = Date.now()) {
  assert(Array.isArray(rows));
  const today = Date.parse(date(now));
  const gaps = [];
  const receipts = new Set();
  let accepted = 0;
  let streak = 0;
  for (let n = 30; n > 0; n--) {
    const target = date(today - n * day);
    const records = rows.filter(r => r?.date === target);
    const problems = [];
    if (records.length !== 1) problems.push(records.length ? 'duplicate day' : 'missing day');
    else {
      const r = records[0];
      if (r.environment !== 'beta' || r.device !== 'physical') problems.push('live device evidence missing');
      if (typeof r.receipt !== 'string' || !r.receipt.trim() || receipts.has(r.receipt.trim())) problems.push('missing or reused receipt');
      else receipts.add(r.receipt.trim());
      if (r.smoke !== true || r.unexplainedStateErrors !== 0) problems.push('smoke or state unresolved');
      if (r.securityReviewed !== true || r.supplyReviewed !== true || r.incidentActionsOpen !== 0)
        problems.push('review or incident unresolved');
    }
    if (problems.length) {
      gaps.push({ date: target, problems });
      streak = 0;
    } else {
      accepted++;
      streak++;
    }
  }
  return { through: date(today - day), accepted, streak, gaps,
    decision: gaps.length ? 'hold' : 'owner_review_required' };
}

if (process.argv[1] && import.meta.url === pathToFileURL(process.argv[1]).href) {
  const rows = JSON.parse(readFileSync(process.argv[2] ?? 'evidence/P7/operating-days.json', 'utf8'));
  const result = expansionReview(rows);
  console.log(JSON.stringify(result, null, 2));
  if (result.gaps.length) process.exitCode = 2;
}

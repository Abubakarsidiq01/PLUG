"use client";

import Link from "next/link";
import { useRef, useState } from "react";
import { reviewCase } from "./actions";

const messages = {
  invalid: "Check the decision, reason and approval token.",
  stale: "The case changed. Reload the queue before deciding.",
  limited: "Wait a minute before requesting another email.",
  denied: "Check your owner session and request a fresh approval.",
  failed: "Couldn’t confirm the result. Retry with the same details or reload the queue.",
  sent: "Check your staff email. The token expires in five minutes. Requesting another replaces it.",
  saved: "Decision recorded.",
};

export function ReviewDecision({ caseId, revision, kind = "rating" }: {
  caseId: string; revision: number; kind?: "rating" | "report" | "recovery";
}) {
  const recovery = kind === "recovery";
  const report = kind === "report";
  const [status, setStatus] = useState<keyof typeof messages>();
  const [sent, setSent] = useState(false);
  const [busy, setBusy] = useState(false);
  type Receipt = Exclude<Awaited<ReturnType<typeof reviewCase>>, string>;
  const [receipt, setReceipt] = useState<Receipt>();
  const retry = useRef("");
  const reset = () => { retry.current = ""; setStatus(undefined); setSent(false); };
  if (receipt) return (
    <div className="card form-stack" style={{ overflowWrap: "anywhere" }}>
      <p role="status">{recovery ? "Routing retry recorded." : "Decision recorded."}</p>
      <p>{receipt.before} → {receipt.after} · {receipt.actor_id}</p>
      <p>{receipt.reason}</p>
      <p className="inspector-note">{receipt.event_id} · {new Date(receipt.recorded_at).toUTCString()}</p>
      <p className="inspector-note">Trace {receipt.trace}</p>
      {recovery ? <Link href="/admin/recovery" prefetch={false}>Refresh stalled requests</Link> : <Link href="/admin/reports" prefetch={false}>Refresh open reports</Link>}
    </div>
  );
  return (
    <form className="card form-stack staff-invite" onSubmit={async event => {
      event.preventDefault();
      if (busy) return;
      const data = new FormData(event.currentTarget);
      retry.current ||= crypto.randomUUID();
      data.set("key", retry.current);
      setBusy(true);
      try {
        const result = await reviewCase(kind, caseId, revision, data);
        if (typeof result === "object") { setReceipt(result); return; }
        if (result === "sent") { setSent(true); retry.current = ""; }
        setStatus(result);
      } catch { setStatus("failed"); }
      finally { setBusy(false); }
    }}>
      {recovery ? <label>
        <input required type="checkbox" name="outcome" value="retry_routing" onChange={reset} disabled={busy} />
        Retry routing for this request
      </label> : <fieldset className="role-choice">
        <legend>Decision about the {kind}</legend>
        <label><input required type="radio" name="outcome" value={report ? "substantiated" : "uphold"} onChange={reset} disabled={busy} /> {report ? "Substantiate report" : "Uphold and count"}</label>
        <label><input required type="radio" name="outcome" value={report ? "dismissed" : "overturn"} onChange={reset} disabled={busy} /> {report ? "Dismiss report" : "Overturn and exclude"}</label>
      </fieldset>}
      <label className="field">Reason for the audit record
        <textarea required className="field-input" name="reason" maxLength={500} onChange={reset} disabled={busy} />
      </label>
      {sent && <label className="field">Approval token
        <input className="field-input" type="password" autoComplete="one-time-code" name="proof" required disabled={busy} />
      </label>}
      {status && <p role="status">{messages[status]}</p>}
      <button type="submit" className="button button-primary" disabled={busy || status === "saved" || status === "stale"}>
        {busy ? "Checking…" : sent ? (recovery ? "Retry routing" : "Record decision") : "Email approval token"}
      </button>
      {sent && <button type="button" className="button button-secondary" disabled={busy} onClick={reset}>Start over</button>}
    </form>
  );
}

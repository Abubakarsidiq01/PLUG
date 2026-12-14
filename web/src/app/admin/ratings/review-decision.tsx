"use client";

import { useRef, useState } from "react";
import { reviewRating } from "./actions";

const messages = {
  invalid: "Check the decision, reason and approval token.",
  stale: "The case changed. Reload the queue before deciding.",
  limited: "Wait a minute before requesting another email.",
  denied: "Check your owner session and request a fresh approval.",
  failed: "Couldn’t confirm the result. Retry with the same details or reload the queue.",
  sent: "Check your staff email. The token expires in five minutes. Requesting another replaces it.",
  saved: "Decision recorded.",
};

export function ReviewDecision({ caseId, revision }: { caseId: string; revision: number }) {
  const [status, setStatus] = useState<keyof typeof messages>();
  const [sent, setSent] = useState(false);
  const [busy, setBusy] = useState(false);
  const retry = useRef("");
  const reset = () => { retry.current = ""; setStatus(undefined); setSent(false); };
  return (
    <form className="card form-stack staff-invite" onSubmit={async event => {
      event.preventDefault();
      if (busy) return;
      const data = new FormData(event.currentTarget);
      retry.current ||= crypto.randomUUID();
      data.set("key", retry.current);
      setBusy(true);
      try {
        const result = await reviewRating(caseId, revision, data);
        if (result === "sent") { setSent(true); retry.current = ""; }
        setStatus(result);
      } catch { setStatus("failed"); }
      finally { setBusy(false); }
    }}>
      <fieldset className="role-choice">
        <legend>Decision about the rating</legend>
        <label><input required type="radio" name="outcome" value="uphold" onChange={reset} disabled={busy} /> Uphold and count</label>
        <label><input required type="radio" name="outcome" value="overturn" onChange={reset} disabled={busy} /> Overturn and exclude</label>
      </fieldset>
      <label className="field">Reason for the audit record
        <textarea required className="field-input" name="reason" maxLength={500} onChange={reset} disabled={busy} />
      </label>
      {sent && <label className="field">Approval token
        <input className="field-input" type="password" autoComplete="one-time-code" name="proof" required disabled={busy} />
      </label>}
      {status && <p role="status">{messages[status]}</p>}
      <button type="submit" className="button button-primary" disabled={busy || status === "saved" || status === "stale"}>
        {busy ? "Checking…" : sent ? "Record decision" : "Email approval token"}
      </button>
      {sent && <button type="button" className="button button-secondary" disabled={busy} onClick={reset}>Start over</button>}
    </form>
  );
}

"use server";

import type { components } from "@/generated/api";
import { cookies } from "next/headers";
import { revalidatePath } from "next/cache";
import { callApi } from "@/lib/staff-api";
import { ACCESS_COOKIE } from "@/lib/staff-console";

export async function reviewCase(kind: "rating" | "report" | "recovery", caseId: string, revision: number, data: FormData) {
  const token = (await cookies()).get(ACCESS_COOKIE)?.value;
  const report = kind === "report";
  const recovery = kind === "recovery";
  const enabled = recovery ? process.env.PLUG_REQUEST_RECOVERY_ENABLED
    : report ? process.env.PLUG_ACCOUNT_SAFETY_ENABLED : process.env.PLUG_RATINGS_ENABLED;
  if (!token || enabled !== "true" || (!recovery && !report && kind !== "rating")) return "denied";
  const reason = String(data.get("reason") ?? "").trim();
  const outcome = data.get("outcome");
  const proof = String(data.get("proof") ?? "").trim();
  const retryKey = String(data.get("key") ?? "");
  const identifier = recovery ? /^req_[A-Za-z0-9-]{1,60}$/ : /^case_[A-Za-z0-9-]{1,60}$/;
  const validChoice = recovery ? outcome === "retry_routing"
    : report ? outcome === "dismissed" || outcome === "substantiated"
    : outcome === "uphold" || outcome === "overturn";
  if (!identifier.test(caseId) || revision < 1 || !Number.isSafeInteger(revision) ||
      !/^[A-Za-z0-9_-]{16,128}$/.test(retryKey) || !validChoice ||
      !reason || [...reason].length > 500) return "invalid";
  const deciding = data.has("proof");
  const pattern = recovery ? /^recovery_[A-Za-z0-9_-]{43,120}$/
    : report ? /^report_[A-Za-z0-9_-]{43,120}$/ : /^approval_[A-Za-z0-9_-]{43}$/;
  if (deciding && !pattern.test(proof)) return "invalid";
  const path = recovery ? `/v1/admin/requests/${caseId}/recovery${deciding ? "" : "/challenge"}`
    : `/v1/admin/${report ? "reports" : "cases"}/${caseId}/${deciding ? "decision" : "challenge"}`;
  type Schemas = components["schemas"];
  const result = await callApi<Schemas["SafetyReportEvent"] | Schemas["RecoveryEvent"] | Schemas["RatingEvent"] | Schemas["RecoveryChallenge"]>(path, {
    method: "POST", token, retryKey, approval: proof,
    body: recovery ? { revision, reason, action: "retry_routing" } : { revision, reason, outcome },
  });
  if (!result.ok) {
    if (result.status === 409) return "stale";
    if (result.status === 429) return "limited";
    if (result.status === 403 || result.status === 401) return "denied";
    return "failed";
  }
  if (!deciding) return "sent";
  if (report || recovery) {
    if (!result.data || !("event_id" in result.data)) return "failed";
    const { actor_id, resource_id, reason: recordedReason, before, after, recorded_at, event_id } = result.data;
    const validTransition = recovery ? result.data.action === "recovery" && before === "submitted" &&
      (after === "routed" || after === "expired") : result.data.action === "report_resolved" && after === outcome;
    if (resource_id !== caseId || !validTransition || reason !== recordedReason || !event_id) return "failed";
    return { actor_id, resource_id, reason: recordedReason, before, after, recorded_at, event_id, trace: result.data.request_id };
  }
  revalidatePath("/admin/ratings");
  return "saved";
}

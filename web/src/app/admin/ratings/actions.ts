"use server";

import type { components } from "@/generated/api";
import { cookies } from "next/headers";
import { revalidatePath } from "next/cache";
import { callApi } from "@/lib/staff-api";
import { ACCESS_COOKIE } from "@/lib/staff-console";

export async function reviewCase(kind: "rating" | "report", caseId: string, revision: number, data: FormData) {
  const token = (await cookies()).get(ACCESS_COOKIE)?.value;
  const report = kind === "report";
  const enabled = report ? process.env.PLUG_ACCOUNT_SAFETY_ENABLED : process.env.PLUG_RATINGS_ENABLED;
  if (!token || enabled !== "true" || (!report && kind !== "rating")) return "denied";
  const reason = String(data.get("reason") ?? "").trim();
  const outcome = data.get("outcome");
  const proof = String(data.get("proof") ?? "").trim();
  const retryKey = String(data.get("key") ?? "");
  if (!/^case_[A-Za-z0-9-]{1,60}$/.test(caseId) || revision < 1 || !Number.isSafeInteger(revision) ||
      !/^[A-Za-z0-9_-]{16,128}$/.test(retryKey) || (report
        ? outcome !== "dismissed" && outcome !== "substantiated"
        : outcome !== "uphold" && outcome !== "overturn") ||
      !reason || [...reason].length > 500) return "invalid";
  const deciding = data.has("proof");
  const pattern = report ? /^report_[A-Za-z0-9_-]{43,120}$/ : /^approval_[A-Za-z0-9_-]{43}$/;
  if (deciding && !pattern.test(proof)) return "invalid";
  const result = await callApi<components["schemas"]["SafetyReportEvent"]>(`/v1/admin/${report ? "reports" : "cases"}/${caseId}/${deciding ? "decision" : "challenge"}`, {
    method: "POST", token, retryKey, approval: proof, body: { revision, reason, outcome },
  });
  if (!result.ok) {
    if (result.status === 409) return "stale";
    if (result.status === 429) return "limited";
    if (result.status === 403 || result.status === 401) return "denied";
    return "failed";
  }
  if (!deciding) return "sent";
  if (report) {
    const { actor_id, resource_id, reason: recordedReason, before, after, recorded_at, event_id } = result.data;
    if (resource_id !== caseId || after !== outcome || reason !== recordedReason || !event_id) return "failed";
    return { actor_id, resource_id, reason: recordedReason, before, after, recorded_at, event_id };
  }
  revalidatePath("/admin/ratings");
  return "saved";
}

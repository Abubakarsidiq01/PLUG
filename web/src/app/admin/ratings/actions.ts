"use server";

import { cookies } from "next/headers";
import { revalidatePath } from "next/cache";
import { callApi } from "@/lib/staff-api";
import { ACCESS_COOKIE } from "@/lib/staff-console";

export async function reviewRating(caseId: string, revision: number, data: FormData) {
  const token = (await cookies()).get(ACCESS_COOKIE)?.value;
  if (!token || process.env.PLUG_RATINGS_ENABLED !== "true") return "denied";
  const reason = String(data.get("reason") ?? "").trim();
  const outcome = data.get("outcome");
  const proof = String(data.get("proof") ?? "").trim();
  const retryKey = String(data.get("key") ?? "");
  if (!/^case_[A-Za-z0-9-]{1,60}$/.test(caseId) || !Number.isSafeInteger(revision) ||
      !/^[A-Za-z0-9_-]{16,128}$/.test(retryKey) || (outcome !== "uphold" && outcome !== "overturn") ||
      !reason || [...reason].length > 500) return "invalid";
  const deciding = data.has("proof");
  if (deciding && !/^approval_[A-Za-z0-9_-]{43}$/.test(proof)) return "invalid";
  const result = await callApi(`/v1/admin/cases/${caseId}/${deciding ? "decision" : "challenge"}`, {
    method: "POST", token, retryKey, approval: proof, body: { revision, reason, outcome },
  });
  if (!result.ok) {
    if (result.status === 409) return "stale";
    if (result.status === 429) return "limited";
    if (result.status === 403 || result.status === 401) return "denied";
    return "failed";
  }
  if (!deciding) return "sent";
  revalidatePath("/admin/ratings");
  return "saved";
}

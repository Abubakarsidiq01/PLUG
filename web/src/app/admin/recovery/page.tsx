import { connection } from "next/server";
import { cookies } from "next/headers";
import { notFound, redirect } from "next/navigation";
import type { components } from "@/generated/api";
import { callApi } from "@/lib/staff-api";
import { ACCESS_COOKIE, REFRESH_COOKIE } from "@/lib/staff-console";
import { ConsoleNav } from "../console-nav";
import { ReviewDecision } from "../ratings/review-decision";

export const metadata = { title: { absolute: "Request recovery — PLUG" } };

const timeFormat = new Intl.DateTimeFormat("en-US", {
  dateStyle: "medium",
  timeStyle: "short",
  timeZone: "UTC",
});

export default async function RecoveryQueue({ searchParams }: PageProps<"/admin/recovery">) {
  await connection();
  if (process.env.PLUG_REQUEST_RECOVERY_ENABLED !== "true") notFound();
  const jar = await cookies();
  const params = await searchParams;
  const refreshUrl = jar.has(REFRESH_COOKIE) && params.r !== "1" ? "/admin/session/refresh?to=%2Fadmin%2Frecovery" : "/admin/login";
  const token = jar.get(ACCESS_COOKIE)?.value;
  if (!token) redirect(refreshUrl);
  const queue = await callApi<components["schemas"]["RecoveryQueue"]>("/v1/admin/recovery", { token });
  if (!queue.ok && queue.status === 401) redirect(refreshUrl);
  return (
    <main>
      <div className="page-head">
        <div className="container">
          <ConsoleNav current="recovery" />
          <p className="overline">Owner review</p>
          <h1 className="title1">Request recovery</h1>
          <p className="page-lede">Only stalled requests with no invitations appear here. A retry uses the original matching rules and may expire the request if nobody is available.</p>
        </div>
      </div>
      <div className="container inspector-body">
        {!queue.ok ? (
          <p className="form-error" role="alert">{queue.status === 403 ? "An owner account is required." : "The queue is unavailable."}</p>
        ) : !queue.data.length ? (
          <p className="card inspector-empty">No stalled requests are eligible for a retry.</p>
        ) : queue.data.map(item => (
          <section className="card queue-card" key={item.request_id + item.revision}>
            <h2 className="title2">Stalled request</h2>
            <p className="queue-meta"><code>{item.request_id}</code></p>
            <p className="queue-meta">Submitted · Last updated <time dateTime={item.updated_at}>{timeFormat.format(new Date(item.updated_at))} UTC</time></p>
            <p className="queue-meta">Retry before <time dateTime={item.retry_before}>{timeFormat.format(new Date(item.retry_before))} UTC</time></p>
            <ReviewDecision kind="recovery" caseId={item.request_id} revision={item.revision} />
          </section>
        ))}
      </div>
    </main>
  );
}

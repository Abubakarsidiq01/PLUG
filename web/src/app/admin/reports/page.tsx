import { connection } from "next/server";
import { cookies } from "next/headers";
import { notFound, redirect } from "next/navigation";
import type { components } from "@/generated/api";
import { callApi } from "@/lib/staff-api";
import { ACCESS_COOKIE, REFRESH_COOKIE } from "@/lib/staff-console";
import { ConsoleNav } from "../console-nav";
import { ReviewDecision } from "../ratings/review-decision";

export const metadata = { title: { absolute: "Safety reports — PLUG" } };

const timeFormat = new Intl.DateTimeFormat("en-US", {
  dateStyle: "medium",
  timeStyle: "short",
  timeZone: "UTC",
});

function formatLabel(value: string) {
  const words = value.replace(/_/g, " ");
  return words.charAt(0).toUpperCase() + words.slice(1);
}

export default async function ReportsQueue({ searchParams }: PageProps<"/admin/reports">) {
  await connection();
  if (process.env.PLUG_ACCOUNT_SAFETY_ENABLED !== "true") notFound();
  const jar = await cookies();
  const params = await searchParams;
  const refreshUrl = jar.has(REFRESH_COOKIE) && params.r !== "1" ? "/admin/session/refresh?to=%2Fadmin%2Freports" : "/admin/login";
  const token = jar.get(ACCESS_COOKIE)?.value;
  if (!token) redirect(refreshUrl);
  const queue = await callApi<components["schemas"]["SafetyReportQueue"]>("/v1/admin/reports", { token });
  if (!queue.ok && queue.status === 401) redirect(refreshUrl);
  return (
    <main>
      <div className="page-head">
        <div className="container">
          <ConsoleNav current="reports" />
          <p className="overline">Owner review</p>
          <h1 className="title1">Safety reports</h1>
          <p className="page-lede">Review the oldest 50 open reports. A decision closes the report and leaves blocks and provider standing unchanged.</p>
        </div>
      </div>
      <div className="container inspector-body">
        {!queue.ok ? (
          <p className="form-error" role="alert">{queue.status === 403 ? "An owner account is required." : "The queue is unavailable."}</p>
        ) : !queue.data.length ? (
          <p className="card inspector-empty">No reports need review.</p>
        ) : queue.data.map(item => (
          <section className="card queue-card" key={item.case_id + item.revision}>
            <h2 className="title2">{formatLabel(item.category)} · {formatLabel(item.subject)}</h2>
            <p className="queue-meta">Case {item.case_id} · <time dateTime={item.submitted_at}>{timeFormat.format(new Date(item.submitted_at))} UTC</time></p>
            {item.reported_user_id && <p className="queue-meta">Reported account {item.reported_user_id}</p>}
            <p className="queue-body-text">{item.detail || "No details supplied."}</p>
            <ReviewDecision kind="report" caseId={item.case_id} revision={item.revision} />
          </section>
        ))}
      </div>
    </main>
  );
}

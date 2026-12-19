import { connection } from "next/server";
import { cookies } from "next/headers";
import { notFound, redirect } from "next/navigation";
import type { components } from "@/generated/api";
import { callApi } from "@/lib/staff-api";
import { ACCESS_COOKIE } from "@/lib/staff-console";
import { ConsoleNav } from "../console-nav";
import { ReviewDecision } from "../ratings/review-decision";

export const metadata = { title: { absolute: "Safety reports — PLUG" } };

export default async function ReportsQueue() {
  await connection();
  if (process.env.PLUG_ACCOUNT_SAFETY_ENABLED !== "true") notFound();
  const token = (await cookies()).get(ACCESS_COOKIE)?.value;
  if (!token) redirect("/admin/login");
  const queue = await callApi<components["schemas"]["SafetyReportQueue"]>("/v1/admin/reports", { token });
  if (!queue.ok && queue.status === 401) redirect("/admin/login");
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
        {!queue.ok ? <p role="alert">{queue.status === 403 ? "An owner account is required." : "The queue is unavailable."}</p>
          : !queue.data.length ? <p>No reports need review.</p>
          : queue.data.map(item => (
            <section className="inspector-section" key={item.case_id + item.revision}>
              <h2 className="title2">{item.category} · {item.subject.replace("_", " ")}</h2>
              <p className="inspector-note">Case {item.case_id} · <time dateTime={item.submitted_at}>{new Date(item.submitted_at).toUTCString()}</time></p>
              <p style={{ overflowWrap: "anywhere", whiteSpace: "pre-wrap" }}>{item.detail || "No details supplied."}</p>
              <ReviewDecision kind="report" caseId={item.case_id} revision={item.revision} />
            </section>
          ))}
      </div>
    </main>
  );
}

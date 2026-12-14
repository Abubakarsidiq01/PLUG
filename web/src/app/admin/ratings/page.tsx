import { connection } from "next/server";
import { cookies } from "next/headers";
import { notFound, redirect } from "next/navigation";
import type { components } from "@/generated/api";
import { callApi } from "@/lib/staff-api";
import { ACCESS_COOKIE } from "@/lib/staff-console";
import { ConsoleNav } from "../console-nav";
import { ReviewDecision } from "./review-decision";

export default async function RatingsQueue() {
  await connection();
  if (process.env.PLUG_RATINGS_ENABLED !== "true") notFound();
  const token = (await cookies()).get(ACCESS_COOKIE)?.value;
  if (!token) redirect("/admin/login");
  const queue = await callApi<components["schemas"]["RatingQueue"]>("/v1/admin/ratings", { token });
  if (!queue.ok && queue.status === 401) redirect("/admin/login");
  return (
    <main>
      <div className="page-head">
        <div className="container">
          <ConsoleNav current="ratings" />
          <p className="overline">Owner review</p>
          <h1 className="title1">Ratings</h1>
          <p className="page-lede">Pending and disputed ratings stay out of provider scores until you decide.</p>
        </div>
      </div>
      <div className="container inspector-body">
        {!queue.ok ? <p role="alert">{queue.status === 403 ? "An owner account is required." : "The queue is unavailable."}</p>
          : !queue.data.length ? <p>No ratings need review.</p>
          : queue.data.map(item => (
            <section className="inspector-section" key={item.case_id + item.revision}>
              <h2 className="title2">{item.status === "held" ? "Disputed" : "Submitted"} · {item.score}/100</h2>
              <p className="inspector-note">Case {item.case_id}</p>
              <p>{item.review || "No written review."}</p>
              {item.dispute_reason && <p><strong>Provider’s reason</strong> {item.dispute_reason}</p>}
              <ReviewDecision caseId={item.case_id} revision={item.revision} />
            </section>
          ))}
      </div>
    </main>
  );
}

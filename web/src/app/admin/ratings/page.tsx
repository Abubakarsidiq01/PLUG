import { connection } from "next/server";
import { cookies } from "next/headers";
import { notFound, redirect } from "next/navigation";
import type { components } from "@/generated/api";
import { callApi } from "@/lib/staff-api";
import { ACCESS_COOKIE, REFRESH_COOKIE } from "@/lib/staff-console";
import { ConsoleNav } from "../console-nav";
import { ReviewDecision } from "./review-decision";

const signals = {
  reciprocal: "These accounts rated each other in the last 30 days.",
  rating_loop: "Three accounts rated one another in a loop within 30 days.",
  repeat_customer: "The same customer rated this provider at least three times in 30 days.",
  rapid_ratings: "This provider received at least five ratings in one hour.",
};

export default async function RatingsQueue({ searchParams }: PageProps<"/admin/ratings">) {
  await connection();
  if (process.env.PLUG_RATINGS_ENABLED !== "true") notFound();
  const jar = await cookies();
  const params = await searchParams;
  const refreshUrl = jar.has(REFRESH_COOKIE) && params.r !== "1" ? "/admin/session/refresh?to=%2Fadmin%2Fratings" : "/admin/login";
  const token = jar.get(ACCESS_COOKIE)?.value;
  if (!token) redirect(refreshUrl);
  const queue = await callApi<components["schemas"]["RatingQueue"]>("/v1/admin/ratings", { token });
  if (!queue.ok && queue.status === 401) redirect(refreshUrl);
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
        {!queue.ok ? (
          <p className="form-error" role="alert">{queue.status === 403 ? "An owner account is required." : "The queue is unavailable."}</p>
        ) : !queue.data.length ? (
          <p className="card inspector-empty">No ratings need review.</p>
        ) : queue.data.map(item => (
          <section className="card queue-card" key={item.case_id + item.revision}>
            <h2 className="title2">{item.status === "held" ? "Disputed" : "Submitted"} · {item.score}/100</h2>
            <p className="queue-meta">Case {item.case_id}</p>
            {item.status === "submitted" && item.risk_signal && (
              <p className="form-warning"><strong>Score paused. </strong>{signals[item.risk_signal]} Check the booking history before deciding.</p>
            )}
            <p className="queue-body-text">{item.review || "No written review."}</p>
            {item.dispute_reason && <p className="queue-body-text"><strong>Provider’s reason:</strong> {item.dispute_reason}</p>}
            <ReviewDecision caseId={item.case_id} revision={item.revision} />
          </section>
        ))}
      </div>
    </main>
  );
}

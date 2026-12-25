import Link from "next/link";
import { cookies } from "next/headers";
import { notFound, redirect } from "next/navigation";
import type { components } from "@/generated/api";
import { callApi } from "@/lib/staff-api";
import { ACCESS_COOKIE, REFRESH_COOKIE } from "@/lib/staff-console";
import { ConsoleNav } from "../console-nav";

export const metadata = { title: { absolute: "Providers — PLUG" } };

function score(value: number | null) {
  return value === null ? "Not enough evidence" : `${value}/100`;
}

export default async function Providers({ searchParams }: PageProps<"/admin/providers">) {
  const jar = await cookies();
  const { cursor, r } = await searchParams;
  if (cursor !== undefined && (typeof cursor !== "string" || !/^[A-Za-z0-9_-]{1,512}$/.test(cursor))) notFound();
  const refreshUrl = jar.has(REFRESH_COOKIE) && r !== "1" ? "/admin/session/refresh?to=%2Fadmin%2Fproviders" : "/admin/login";
  const token = jar.get(ACCESS_COOKIE)?.value;
  if (!token) redirect(refreshUrl);
  const result = await callApi<components["schemas"]["AdminProviderPage"]>(
    "/v1/admin/providers" + (cursor ? "?cursor=" + encodeURIComponent(cursor) : ""), { token });
  if (!result.ok && result.status === 401) redirect(refreshUrl);

  return (
    <main>
      <div className="page-head">
        <div className="container">
          <ConsoleNav current="providers" />
          <p className="overline">Owner review</p>
          <h1 className="title1">Providers</h1>
          <p className="page-lede">Check who can receive requests and how each provider’s current score was calculated.</p>
        </div>
      </div>
      <div className="container inspector-body">
        {!result.ok ? (
          <p className="form-error" role="alert">{result.status === 403 ? "An owner account is required." : "The provider list is unavailable. Try again later."}</p>
        ) : !result.data.items.length ? (
          <p className="card inspector-empty">No providers on this page.</p>
        ) : result.data.items.map(provider => {
          const breakdown = provider.score_breakdown;
          const skills = [...provider.skills.map(skill => skill.display), ...(provider.custom_skills ?? [])];
          return (
            <section className="card queue-card" key={provider.user_id}>
              <h2 className="title2">{provider.display_name || "Unnamed provider"}</h2>
              <p className="queue-meta">{provider.user_id}</p>
              <p><strong>{provider.standing === "suspended" ? "Suspended" : provider.accepting ? "Accepting requests" : "Paused"}</strong></p>
              <p>{skills.join(", ") || "No skills listed"} · {(provider.travel_radius_m / 1609.344).toFixed(1)} mi radius</p>
              <details className="detail-disclosure">
                <summary>Trust score · {provider.score.state === "new" ? "Too new" : score(provider.score.value ?? null)}</summary>
                <p className="queue-meta">{provider.score.completed_jobs} completed jobs · {breakdown.version}</p>
                <dl className="detail-dl">
                  <dt>Completion</dt><dd>{score(breakdown.completion.value)}</dd>
                  <dt>Responsiveness</dt><dd>{score(breakdown.responsiveness.value)}</dd>
                  <dt>Reliability</dt><dd>{score(breakdown.reliability.value)}</dd>
                  <dt>Standing</dt><dd>{score(breakdown.standing.value)}</dd>
                </dl>
              </details>
            </section>
          );
        })}
        {(cursor || (result.ok && result.data.next_cursor)) ? (
          <p className="inspector-pager">
            {cursor ? <Link className="text-link" href="/admin/providers" prefetch={false}>Back to first page</Link> : null}
            {result.ok && result.data.next_cursor ? (
              <Link className="text-link" href={`/admin/providers?cursor=${encodeURIComponent(result.data.next_cursor)}`} prefetch={false}>Next providers</Link>
            ) : null}
          </p>
        ) : null}
      </div>
    </main>
  );
}

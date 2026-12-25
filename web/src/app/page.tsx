import { publicMetadata } from "../lib/public-metadata";
import type { Metadata } from "next";
import Link from "next/link";
import { CONTACT_EMAIL, JOIN_HREF, JOIN_LABEL } from "./_components/site-chrome";
import { PlugMarkAnimated } from "./_components/brand-art";
import { TruthBadge, type TruthLabel } from "./_components/truth-badge";

// Manual v4 §12A and §15: both ask types, with private-test limitations explicit.
// Every sentence here must be true of the private test today: no metrics,
// testimonials, logos, counters, ratings or stock imagery (§15.1, §16.4).
export const metadata: Metadata = publicMetadata("/", {
  title: { absolute: "PLUG: find a local service that fits your budget and time" },
  description:
    "Tell PLUG what you need in plain words. It picks out the service, budget, and time, then shows who nearby can help. Invite-only private test on iPhone.",
});

// The three steps, tied to the worked example in the hero. The "result" lines say
// only what the private test does today (demo suppliers, no offers when no match).
const steps = [
  {
    title: "You ask",
    body: "Say what you need in plain words, or tap a prompt. Boot repair, a plumber, or a haircut all fit.",
    result: "“Fix the heel on my boots for $45 tomorrow”",
  },
  {
    title: "PLUG reads it",
    body: "It pulls out the service, your budget, your timing, and the area. If something is unclear, it asks one quick question with tappable choices.",
    result: "Shoe repair · up to $45 · tomorrow · near you",
  },
  {
    title: "You see who can help",
    body: "Service asks match on skills, distance, and open hours. Place questions get their own answer state. During this private test, offers use demo data and live place answers aren’t ready yet.",
    result: "Demo offers from the Ruston test zone, or an empty list if nothing fits",
  },
];

const truthRows: { label: TruthLabel; meaning: string }[] = [
  { label: "confirmed", meaning: "Verified by a business or scout within the freshness window." },
  { label: "recent", meaning: "Checked recently. The result notes how old that check is." },
  { label: "estimated", meaning: "Based on patterns or older checks. Treat it as approximate." },
  { label: "unknown", meaning: "Not enough reliable evidence, so PLUG says so instead of guessing." },
  { label: "not_verified", meaning: "Pulled from the web and unchecked by a person. Always dashed, never treated as human-checked." },
];

const example = [
  { key: "Service", value: "Shoe repair" },
  { key: "Budget", value: "Up to $45" },
  { key: "When", value: "Tomorrow" },
  { key: "Where", value: "Near you" },
];

export default function Home() {
  return (
    <main className="home">
      <section className="hero" aria-labelledby="home-title">
        <div className="container hero-grid">
          <div className="hero-copy">
            <PlugMarkAnimated className="hero-mark" />
            <h1 id="home-title" className="display">
              Ask for a service. Ask about a place.
            </h1>
            <p className="lede">
              Say what you need in plain words and PLUG shows who nearby can help.
              Live answers about places aren’t ready in this private test yet, so those
              questions come back as Unknown.
            </p>
            <div className="hero-action">
              <Link href={JOIN_HREF} className="button button-primary">{JOIN_LABEL}</Link>
              <p className="hero-facts">Invite-only iPhone test in the US. Free while we test.</p>
            </div>
          </div>

          <figure className="card example-card">
            <figcaption className="example-label">How PLUG reads your ask</figcaption>
            <p className="example-quote">“Fix the heel on my boots for $45 tomorrow”</p>
            <dl className="kv">
              {example.map((row) => (
                <div key={row.key} className="kv-row">
                  <dt>{row.key}</dt>
                  <dd>{row.value}</dd>
                </div>
              ))}
            </dl>
            <p className="example-caption">Sample ask — not a live offer.</p>
          </figure>
        </div>
      </section>

      <section id="how-it-works" className="band band-card" aria-labelledby="how-title">
        <div className="container">
          <h2 id="how-title" className="title2">How an ask works</h2>
          <ol className="steps">
            {steps.map((step) => (
              <li key={step.title}>
                <h3 className="title3">{step.title}</h3>
                <div>
                  <p>{step.body}</p>
                  <p className="step-result">{step.result}</p>
                </div>
              </li>
            ))}
          </ol>
        </div>
      </section>

      <section id="truth-labels" className="band band-paper" aria-labelledby="truth-title">
        <div className="container split">
          <div className="split-intro">
            <h2 id="truth-title" className="title2">Every answer shows how we know</h2>
            <p>
              Each result carries a label set by the server from the evidence behind it.
              The app shows it as sent — it never upgrades a label over time, and it never
              hides Unknown just to look busy.
            </p>
          </div>
          <div className="card table-card">
          <table className="truth-table">
            <caption className="visually-hidden">What each truth label means</caption>
            <thead>
              <tr>
                <th scope="col">Label</th>
                <th scope="col">What it means</th>
              </tr>
            </thead>
            <tbody>
              {truthRows.map((row) => (
                <tr key={row.label}>
                  <th scope="row"><TruthBadge label={row.label} /></th>
                  <td>{row.meaning}</td>
                </tr>
              ))}
            </tbody>
          </table>
          </div>
        </div>
      </section>

      <section id="status" className="band band-ink" aria-labelledby="status-title">
        <div className="container split">
          <div className="split-intro">
            <h2 id="status-title" className="title2">Where things stand right now</h2>
            <ul className="plain-list">
              <li>We’re running an invite-only private test on iPhone.</li>
              <li>
                Every provider shown today is demo data from a test zone in Ruston, Louisiana —
                not a real business.
              </li>
              <li>
                If nothing matches, you’ll see an empty list. Place questions return Unknown
                until live answers are ready. PLUG never makes either one up.
              </li>
              <li>Nobody is contacted and nothing is booked yet.</li>
            </ul>
            <div id="offer" className="offer-section">
              <h3 className="title3">Put your skills on PLUG</h3>
              <p>Invited testers can also list a service from the same account. Describe what
                you do, confirm your skills, and set your travel area and hours.
                Messaging and booking come later.</p>
              <p>Interested in testing? Write to <a href={`mailto:${CONTACT_EMAIL}`} className="text-link">{CONTACT_EMAIL}</a>.</p>
            </div>
          </div>
          <aside className="card rules-card" aria-labelledby="rules-title">
            <h3 id="rules-title" className="title3">Lines we won’t cross</h3>
            <ul className="square-list">
              <li>Show a price a business didn’t give us.</li>
              <li>Make up wait times or open slots.</li>
              <li>Reach out to businesses that haven’t opted in.</li>
              <li>Sell your personal information.</li>
            </ul>
          </aside>
        </div>
      </section>
    </main>
  );
}

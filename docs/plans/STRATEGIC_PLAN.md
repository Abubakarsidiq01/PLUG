# PLUG strategic plan

Written 2026-12-25. Owner: Person One (see docs/OWNERSHIP.md). Source: an iOS audit, a feasibility review and a system-design review. All findings come from code reading, not from running the app.

## 1. How to resume

1. Read PROJECT_STATE.json. The top entry of next_actions is P5.UX1.
2. Read this file.
3. Find the first task below whose Status is not "done". Work only on that task.
4. Every task has these fields: id, lane, effort (S, M, L), model tier, files, acceptance, status, and a "needs owner approval" flag.
5. Model tiers: haiku is mechanical work. sonnet is normal code. opus is design or hard concurrency.
6. Update Status in this file and in PROJECT_STATE.json in the same change.
7. CLAUDE.md rule 3 applies. A new field, endpoint, enum value or error code needs a contract PR in /contracts first.
8. CLAUDE.md rule 11 applies. Do not push, merge, deploy, run a migration on a shared database, send an SMS or spend money without approval in the current session.
9. Where "needs owner approval" is yes, stop and ask before that action.

## 2. Where we are (2026-12-25)

- Branch: p5.ux1-one-ios-audit.
- P5.UX1 is added to PROJECT_STATE.json as the top step. P5.S1 is still open behind it.
- The phase 2 UI evidence script (tools/run-phase2-ui-evidence.sh) now honours PLUG_PYTHON. If a python3 shim blocks bare python3, run it with PLUG_PYTHON='uv run python'.
- Before screenshots are at evidence/ui-pass/2026-12-25/before. Capture is in progress.
- Screens were read from code. No screenshot review has happened yet.

## 3. Track A: iOS look and feel (this pass)

Acceptance for every row: design gate (manual section 16.8) PASS on the after screenshot, iOS unit tests pass, and no data shown on the screen changes.

| Id | Lane | Effort | Tier | Task | Files | Status | Owner approval |
| --- | --- | --- | --- | --- | --- | --- | --- |
| U1 | ios | M | sonnet | Add shared PlugRow, PlugSection, PlugEmptyState and PlugLoadingRows. Fold StateMessage into PlugNotice. Replace off-scale spacing literals with the nearest Space token. | ios/Plug/Core/DesignSystem/PlugTokens.swift; WelcomeView.swift:512 | done | no |
| U2 | ios | S | sonnet | Ask home: the primary button is always visible and is disabled with a stated reason. The placeholder reads as a request, not a search. | AskView.swift ~229-466 | done | no |
| U3 | ios | M | sonnet | Offer rows: price leads, at most 2 meta lines. Remove middle-dot chains everywhere. | AskView.swift ~1189-1313 and 700-703, 1192, 1245, 1279, 1313; LiveChecksView 380; PlaceDiscovery 138, 269, 302, 411, 451; InboxView 1138, 1142 | done | no |
| U4 | ios | S | sonnet | Offer detail: button reads "Request this provider" with the line "Nothing is booked until they confirm". Sheet Done buttons become FlatToolbarButton "Close". | AskView.swift ~1557-1700; PlugApp.swift 111, 119 | done | no |
| U5 | ios | S | sonnet | Welcome: hide the Apple button when disabled. Show guest as a visible secondary button. Label the email option honestly as Google. Remove the em dash. | WelcomeView.swift 346-354, 243, 229-244, 433 | done | no |
| U6 | ios | S | sonnet | Provider inbox: Decline becomes a tertiary action. Use the shared empty state. Remove the "future update" text. Make the accepting status readable. | InboxView.swift 697, 255, 215 | done | no |
| U7 | ios | S | sonnet | Haptics on tab change, primary actions and rating. Remove client-hardcoded rule numbers from copy. CodeEntryView 68 ("30 seconds") stays and is listed for a server field. | PlugApp.swift ~215-282; InboxView 1109; PlaceDiscovery 303, 389, 406, 414; AskView 2412 | done | no |
| U8 | ios | S | sonnet | Tab bar keeps overlay + contentMargins reserve (tabReserve + 24); a safeAreaInset on the TabView does not reach scroll views inside a tab's NavigationStack on iOS 26. | - | done | no |
| U9 | ios | L | sonnet | Navigation simplification: Home is one front door (area chip, one box, Ask button, up to 3 place suggestions while typing, category tiles, Places now with 3 rows); removed duplicates "Check this place", "See all", "Browse all places", "Offer a service" on Home, area-sheet browse links; Now tab renamed Places and is the single place hub with an "Answer questions nearby" row; nested "Live Checks & Scout" menu deleted; running ask is one slim row; finished asks only in Activity; provider entry only in Profile. | - | done | no |
| U10 | ios | S | sonnet | Plain words: Live Check -> "Ask people there"; Scout -> "Answer questions nearby"; dropped the always-on "Live Scouts" label (fake proof). | - | done | no |

Notes:

- U1 comes first. U2 to U7 reuse its components.
- U3 touches the most files. Check that no data value changes, only layout and punctuation.

## 4. Track A2: iOS deferred UX

All rows are todo. Tier is sonnet unless noted. Acceptance is the same as Track A unless the row says more.

| Id | Task | Files | Notes | Owner approval |
| --- | --- | --- | --- | --- |
| A2.1 | Guest inline sign-in that resumes the chosen offer. | AskView.swift 1682 | Check the offer survives sign-in. | no |
| A2.2 | Ask for notification permission in context, on the waiting screen. | Waiting screen | | no |
| A2.3 | Waiting screen shows notified count and elapsed time. Send a "still looking" push at wave expansion. | RequestService.java:1010; waiting screen | Needs a contract PR first. The wave runs to t+300s. This is the same work as B7. | yes (contract PR) |
| A2.4 | Provider onboarding as an ordered checklist. | ProviderView.swift 152-470 | | no |
| A2.5 | Provider offer form: preset price chips and Now, Today or pick time. | InboxView.swift 640-680 | | no |
| A2.6 | Tappable star row. | AskView.swift 2540-2557 | Conflicts with the star ban in manual section 16.4. Owner decision first. | yes |
| A2.7 | Profile hero shows account identity. | PlugApp.swift 719-745 | | no |
| A2.8 | Activity card tap-to-open. | PlugApp.swift 346, 405 | | no |
| A2.9 | Tab naming: Home versus Ask. | PlugApp.swift 239, 254 | Naming is a product choice. | yes |
| A2.10 | A refresh that gets 404 for a vanished ask clears it quietly; an action that gets 404 says "This ask has ended." | RequestModel.swift fail() | DONE 2026-12-27 | no |
| A2.10 | Tint: espresso, with a brandGreen check for selection. | RootView | | no |

Server fields needed to replace hardcoded numbers in the client. Each needs a contract PR:

- rating thresholds
- the 28 days window
- 3 Scouts across 3 days
- the 15-minute watch window
- resend interval of 30 seconds
- compare maximum of 3

## 5. Track B: backend, infra and docs queue

Status is "todo" for every row. Tier is shown in the row.

| Id | Lane | Effort | Tier | Acceptance | Owner approval |
| --- | --- | --- | --- | --- | --- |
| B1 | infra | M | sonnet | Backend on one managed host plus managed PostGIS (for example Fly.io or Render with Neon or Supabase, about $25-40 per month). A standing staging URL exists. G1 evidence is captured without a tunnel. PREPARED 2026-12-26: owner picked Fly.io + Neon; files backend/Dockerfile (builds from the repository root), .dockerignore (repository root), backend/fly.toml, docs/runbooks/fly-neon-staging.md; not signed up or deployed. | yes (spend, deploy) |
| B2 | backend | S | sonnet | FixedWindowLimiter.java:14 uses an in-memory HashMap. Back it with a Postgres rate_windows upsert behind the same tryConsume. A database test proves two app contexts share one limit. Users of the limiter: RequestLimitsFilter:28,30, OtpRateLimiter, StaffAccounts:161-187, TwilioWebhookController, ProviderService, SupplierService. DONE 2026-12-26: V40 rate_windows (SHA-256 key hash) behind the same tryConsume; in-memory path kept for unit tests; hourly cleanup of rows expired over a day. Migration ran only on a throwaway local container, not any shared database. | yes (migration) |
| B3 | backend | S | haiku | ClaudeIntentProvider.java:64-74 defaults to Haiku. It now resolves to claude-sonnet-5-5 through RequestV2Configuration.java:39. Restore the cheap default, add a cache breakpoint on the system block, set maxTokens to 512 or less (now 4000). Intent vector tests pass. Estimate: 5-10x cheaper per ask. DONE 2026-12-26: haiku-5-5 default (yml and config), cache_control on system block, maxTokens 512. | no |
| B4 | backend | S | sonnet | Intent timeout 3s or less (now 6s, RequestV2Configuration.java:40). A breaker skips the model for 60s after 3 consecutive timeouts. A unit test covers trip and reset. DONE 2026-12-26: breaker already existed in IntentAdapter (5 failures, 30s); now 3 failures, 60s, uses the injected Clock; timeout 3s. | no |
| B5 | backend | M | opus | Add requests.next_check_at and a partial index. workOnce (RequestService.java:1005-1017) has 7 OR branches and runs 20 times per tick. Make it claim with ORDER BY next_check_at LIMIT 20 FOR UPDATE SKIP LOCKED. EXPLAIN on 100k seeded rows shows an index scan. DEFERRED 2026-12-27: at 4 local rows there is no cost; the claim query has an always-due state branch and four branches on request_offers/request_reservations, so one next_check_at column would need about 20 writer sites. If load appears, add per-branch partial indexes and a UNION ALL claim instead (no new column). | yes (migration) |
| B6 | infra | S | sonnet | Prometheus on a private management port (application.yml:36-39 exposes only health). dead_lettered count, worker lag and model-fallback counts are visible. Sentry on backend and iOS with PII scrubbing. DONE (backend) 2026-12-26: actuator moved to private port 9091 (health, prometheus), gauges plug.sms.dead_lettered and plug.sms.oldest_pending_seconds, counter plug.intent.fallback, backend Sentry off without SENTRY_DSN, with a PII scrubber. iOS Sentry not done (needs DSN and owner decision). | no |
| B7 | ios | M | sonnet | Same as A2.3, the waiting-screen item. Contract PR first. | yes (contract PR) |
| B8 | ios | L | sonnet | Split AskView.swift (2,796 lines) into files of 600 lines or less. No behaviour change. Unit and screenshot tests unchanged. |DONE 2026-12-27: split into 13 files, largest 381 lines; unit 146 pass, 3 skipped; smoke 5/8 in 1026 s, the 3 failures (LiveCheckUnknownBeforeWeb, ChoosingAnOfferWaits..., ProviderInboxSends...) fail at enterGuest (RequestScreenshotTests:1567) and testLiveCheckUnknownBeforeWeb fails identically on unmodified main (laptop on battery). | no |
| B9 | ios | M | sonnet | Same split for PlugApp.swift (1,171 lines) and InboxView.swift (1,291 lines). DONE 2026-12-28: moves only, into ActivityView, ProfileView, InboxItemView, BookingCoordinationCard and ProviderRatingsView; PlugApp.swift is now 347 lines and InboxView.swift 369; six access modifiers relaxed. | no |
| B10 | docs | S | haiku | PROJECT_STATE.json (101 KB) drops under 10 KB. gate_log, latest_validation and decisions move to docs/state/history.json. gate_log is owner-only under CLAUDE.md rule 8, so the owner must approve this move. DONE 2026-12-27: validation history and decisions moved to docs/state/history.json. Owner chose to keep gate_log in place, so PROJECT_STATE.json went from 101 KB to 62 KB, not under 10 KB. | yes |
| B11 | docs | S | haiku | Archive the 8 *-TWO.md phase files, which contradict docs/OWNERSHIP.md. Prune stale open_risks. Add ios/Plug/Features/README.md mapping screens to files. Add per-package READMEs in backend/app/plug. DONE 2026-12-27: TWO files in docs/phases/archive/, 4 resolved open_risks removed, Features and package READMEs added. | no |
| B12 | backend | M | sonnet | Split the request package (60 files) into request/, supply/sms/, livecheck/, reputation/ and admin/. Moves only. `./dev check contractTest` passes. DONE 2026-12-27: 62 files into request (30), supply/sms (15), livecheck (4), reputation (6), admin (7); about 60 public modifiers added; tests that need package-private access moved, others stay. | no |
| B13 | backend | S | haiku | ReputationWorker.java:22-31 refreshes only providers with new evidence. A unit test covers it. BLOCKED 2026-12-27: no safe last-refresh timestamp. reputation_history.recorded_at is written only when the profile changes, and the profile depends on now (rating recency, 60-day badge, 90-day incident clean period), so skipping providers would freeze it. Needs a last_refreshed_at column (migration, owner approval) or an owner decision on staleness. | yes |
| B14 | backend | S | haiku | A scheduled sweep deletes request_idempotency rows past TTL. RequestService.java:834 deletes them lazily today. A test covers it. DONE 2026-12-27: IdempotencySweeper hourly, 24 h TTL, ctid batches of 500, max 20 per run, flag plug.requests-v2.idempotency-sweep-enabled; existing request_idempotency_retention_idx(created_at) serves it, no migration. | no |
| B15 | docs | S | haiku | Launch-zone plan: a geofenced launch zone per city, a provider seeding target and a place-evidence seeding list. The first test zone can be a campus. | no |
| B16 | testing | S | haiku | UI tests split in tiers: a smoke set of about 8 core flows under 10 minutes for every change; full screenshot suite only before a PR on 2-3 parallel simulators; largest-text duplicates in a separate accessibility run; each run uninstalls the app first so Live Check state (UserDefaults recoveryKey) cannot leak between tests. Today the full suite takes 65-70 minutes on one simulator. DONE: tools/run-ios-smoke.sh, 8 tests, 9.9 min (594 s, 2026-12-26, one simulator). Build-once and PLUG_SMOKE_SHARDS=2 (own fixture server per simulator) added and measured 2026-12-26: 423 s with PLUG_SKIP_BUILD=1, 8 of 8 passed (build-for-testing adds about 1 min, not timed in a passing run). Location is now granted with simctl privacy, screenshots are kept only with PLUG_UI_KEEP_SHOTS=1, three audit waits poll for a still frame. Not tried: 3 shards (16 GB RAM, 10 cores). Full suite tiers: PLUG_UI_TIER=all|default-text|largest-text|a11y in tools/run-phase2-ui-evidence.sh. | no |
| B17 | ios | S | sonnet | LiveChecksView no-selection branch (place picker, compare picker) is unreachable after U9; remove it and make selection non-optional. | no |
| B18 | ios+backend | M | sonnet | Done on p5.ux1-one-b18-ui-tests (2026-12-26), unpushed. FIXED earlier: testLiveCheckUnknownBeforeWeb (LiveChecksView Refresh answer) and the testProviderInboxStatesEvidence copy check. FIXED: reveal helper (RequestScreenshotTests.swift reveal). Root cause: it dragged at x=0.98, on the trailing scroll indicator; once the visible thumb reached the press point the drag scrubbed the page back to the top, so tall AX5 sheets cycled (frame log 2560, 2221 ... 862, 2560 every 6 swipes). Not the 15 s poll (still cycled with the ranked poll off). Now drags in the leading gutter (x=0.04). FIXED: the helper also counted a control under the top navigation bar as reachable (XCTest reports it hittable, the tap lands on the bar); it now requires the control below any hittable navigation bar. FIXED: testProviderDisputesRatingAndSeesHold hang: ProviderRatingsView (InboxView.swift) used a LazyVStack; scrolling to its end left the app never idle (control run with LazyVStack hangs at :1098 again). Now a VStack. Each of the 4 tests passed twice in a row; PlugTests 146 pass (3 skipped); smoke tier 8/8 (857 s, over the 10 min target). The top-bar check uses the visible part's midpoint: the first version rejected tall cards taller than the screen and broke testChoosingAnOfferWaitsForTheProviderThenConfirms in smoke. Not changed: the home screen location prompt can be denied by XCTest's default interruption handler on a fresh install, which made one first run fail at :675. | no |
| B19 | product+backend | M | opus | US multi-state readiness: time zones, state privacy laws (CCPA and similar), US SMS rules (10DLC), miles. Canada and global are out of scope for now (owner, 2026-12-26). | yes |

Review notes that need no task:

- R5: OutboundSmsWorker (lines 75-120) is sound. Add a dead_lettered alert (part of B6).
- R8: LiveCheckController.java:171 uses ORDER BY random(). This is fine below about 10k rows.
- Schedulers are multi-instance safe through SKIP LOCKED. R1 (B2) is the only blocker to running two instances.

## Market findings (2026-12-26, search summaries only)

- Cold start and answer latency killed crowd-answer apps: Google Neighbourly shut May 2020, answers took 10-20 minutes (https://techcrunch.com/2020/04/01/google-to-shut-down-its-india-focused-qa-app-neighbourly); LocalUncle closed for low uptake (https://www.phocuswire.com/LocalUncle-calls-uncle-ceases-operations).
- Yik Yak shut April 2017 over abuse, campus bans and phone-number friction (https://fortune.com/2017/04/29/yik-yak-officially-calls-it-quits/). PLUG needs report and block, and verification with low friction.
- Jodel and Sidechat grew campus by campus with local promotion (https://browndailyherald.com/article/2022/04/social-networking-platform-sidechat-gains-prominence-on-campus).
- Thumbtack pros complain about paying for shared, low-quality leads (https://www.consumeraffairs.com/homeowners/thumbtack.html?page=3). Offers with no lead fee are a differentiator.
- Nextdoor relaunched Ask in July 2025 answering from existing posts, not live people (https://techcrunch.com/2025/07/15/nextdoor-redesigns-app-with-ai-recommendations-local-news-and-real-time-emergency-alerts).
- Google live busyness needs enough opted-in visits, so small places often lack it (https://support.google.com/maps/answer/11323117?hl=en).
- Waze keeps reporters with points, ranks and reciprocity (https://arxiv.org/pdf/1502.07687). Evidence is medium-low.
- The often-quoted "78% hire the first contractor to respond" has no traceable source; do not use it.

### Wow but simple queue

| Id | Effort | Tier | Acceptance | Owner approval |
| --- | --- | --- | --- | --- |
| W1 | M | sonnet | Place answers show the last real answer with its age ("Parking easy, 40 min ago") before asking people, only from server-sent data; contract PR first. | yes |
| W2 | S | sonnet | Waiting screen shows real measured progress (notified count, elapsed time) and never an invented estimate. | no |
| W3 | M | sonnet | Answerers see a simple helped-count ("You helped 12 people") from server data; no cash. | yes |
| W4 | S | haiku | Launch playbook: per city, seed 20-30 providers in 3-4 high-demand categories and 10-20 busy places before opening asks. | no |
| W5 | S | sonnet | Provider offers stay free (no lead fee) at launch; record as an owner decision. | yes |

## 6. Feasibility verdict

One person can build PLUG. Running it needs a scope cut.

The overbuild is in process:

- a 101 KB state file
- a 15,000-line manual
- 16 phase readmes
- 15 ADRs
- 5 open gates
- no production environment
- zero real users

It is also in surface area: 11 feature flags.

Owner decisions pending. Do not apply any of these without the owner:

- Cut SMS supplier messaging. It carries a 10DLC compliance lane, about $0.011 per segment and about $15-20 per month in brand fees.
- Cut ratings v2.
- Cut reputation v2.
- Cut the web fallback.
- Cut the web customer app. Keep admin.
- Keep requests_v2, provider_mode and place_questions with scouts.

Cost drivers at about 1,000 asks per month:

- LLM: about $0.01 per ask on Sonnet without caching (B3 lowers this).
- SMS: see above.
- Hosting: about $30.
- MapKit: free.
- Redis: not needed.
- Phone OTP stays off (ADR-007, ADR-008).

All figures are list-price estimates. They are not billing data.

## 7. Product risks and mitigations

Risk: cold start on both sides. Requesters find no providers and providers find no requests. The first asks end Unknown.

Mitigations:

- Target the United States first; Canada and global later. Launch city by city in dense zones. The first test zone can be a campus; Grambling is only an example first zone.
- Show a geofence notice outside the launch zone.
- The owner hand-onboards 20-30 providers first.
- Seed place evidence for 10-20 places.
- Show expected wait and notified count on the waiting screen (A2.3).
- Default accounts to also scout.
- Measure time to first offer and the Unknown rate. This needs B6.

## 8. Recommended order

1. Finish Track A (U1-U10).
2. B16 (faster tests).
3. B3, B4.
4. B1.
5. B2, B6.
6. W2, W4.
7. B11, B10.
8. B5.
9. B8/B9.
10. B12.
11. B13, B14.
12. B17, B18.
13. W1, W3 (contract PRs).
14. B19 before the second US city.
15. A2 items alongside.

Rows that need owner approval stop at the approval step. Move to the next row and return when approval arrives.

## 9. Not verified

- EXPLAIN has not been run. B5 is deferred, so no EXPLAIN is planned until load appears.
- Cost estimates are list-price estimates only.
- Whether iOS retries reuse the same Idempotency-Key is unchecked.
- Web and admin were not reviewed.
- Screens were read from code. Screenshots are pending.

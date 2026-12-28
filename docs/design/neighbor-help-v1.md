# Neighbor help v1

Status: Approved by the owner 2026-12-27 with contract 0.14.0. Messages after accept added in contract 0.15.0 (approved 2026-12-27).

## Problem

Some asks ("my pipe is broken, can anyone help?") are small enough that a neighbor
would do them. Today only skill-matched providers see a service ask, and they quote
paid offers. People nearby who would help for free, or for a small price they set,
have no way to say so.

## What it does

A live service ask goes to the matched providers exactly as now (paid Offer flow,
unchanged) and, in parallel, to up to 5 nearby members who opted in to help neighbors.
A helper replies "I can help", free or with their own price. The asker sees those
replies in a separate list and may accept one.

A neighbor reply is not an Offer. It is never ranked, never booked and never a truth
label. Accepting changes nothing about the request status or any booking.

## Rules

- Opt-in persists until turned off. It lives on the existing "Answer questions
  nearby" screen, so there is one place to opt in.
- The server stores only a coarse area: latitude and longitude rounded to 2 decimals
  (about 1 km) on the server, with `updated_at`. The app sends it on open. An area
  older than 14 days is ignored.
- Fan-out runs for every live service ask that passes restricted-intent screening.
  Up to 5 helpers within 1 mile (1609 m), nearest first.
- Excluded: the asker, either side of a block, guests (as helper or asker),
  `licence_required` asks.
- Caps: each helper at most 3 neighbor asks per hour and 10 per day; each asker at most 3
  fan-outs per day.
- A helper sees only `service_name`, `category`, distance (fuzzed by up to 250 m, rounded up to 500 m) and
  `expires_at`. No free text, no coordinates, no name.
- Reply: `price_cents` null (free) or an integer of at least 1, typed by the helper;
  currency USD; note up to 200 characters; one reply per helper per ask;
  `Idempotency-Key` required.
- The asker sees initials, `distance_m`, `price_cents` or null, note, `replied_at`
  and `accepted`. One accept per request (409 `already_accepted`).
- Everything sits behind `plug.neighbors.enabled`, default off. Routes are 404 when off.

## Contract notes

- New 409 reasons are `details[0].code` tokens (`request_closed`, `already_replied`,
  `already_accepted`) under the existing `conflict` code. No top-level error code added.
- Validation is 400 `validation_failed`, the existing convention. 422 stays
  `restricted_intent` only.
- Reply ids start `nrp_`, helper-side ask ids start `nbr_`. The helper never sees the
  request id, so a helper cannot look up the asker's request.

## Cut from v1

Push notifications, payments, ratings, free text shown to helpers,
helper profiles, ranking of neighbor replies, any booking state.

Address sharing is not in any contract version yet. Messaging after accept is step 5,
contract 0.15.0 (see Messages below).

## Messages (step 5, contract 0.15.0)

- Routes: `GET`/`POST /v1/neighbors/replies/{reply_id}/messages` and
  `POST /v1/neighbors/replies/{reply_id}/messages/close`. Only the asker and the helper
  of an accepted reply. The helper finds the thread through `reply_id` on their accepted
  ask, which stays in their asks list while the thread is readable.
- Body: 1 to 500 characters with a non-space character. Phone numbers, links and handles
  are refused with the reply-note filter (400 `validation_failed`, field `body`,
  `contact_details`). `Idempotency-Key` required on send. Control characters, newlines
  included, are refused (`invalid`), so the app turns every line break into one space
  before it counts or sends the text.
- Either party may close; closing twice is fine. After close, or 7 days after accept,
  sending is 409 `messages_closed`. Reading stays allowed until the 30-day purge, which
  deletes messages with the ask.
- A uniform 404 for flag off, malformed id, a caller who is not one of the two parties,
  a reply not accepted or a block either way. 403 for guests or a suspended sender.
- Limits: send 10 per minute per caller and 50 per sender per thread per rolling 24 h;
  read 60 per minute per caller. 429 `rate_limited` with Retry-After.
- Never sent to the model, never logged, never pushed. The app polls every 10 s with
  `after` = the newest id it got from a read (never the id of its own send), only while
  the thread screen is open, and drops repeats by `message_id`.
- V43 `neighbor_messages` must be applied before the flag is on.

Copy (PM, 2026-12-27):

- Empty: "No messages yet. Say when and where you can meet."
- Contact refused: "Phone numbers, links and handles aren’t allowed in messages."
- Rate limited: "You’re sending too fast. Try again in a minute."
- Too long: "Keep it to 500 characters."
- Closed: "This chat is closed."
- Close confirm: "Close this chat? Neither of you can send more messages."
- Offline: "Couldn’t send. Please try again." Also used when closing fails.
- Not available: "This chat isn’t available."
- Close confirm buttons: "Close chat" and "Keep chatting"
- Bubble labels for VoiceOver: "Neighbor" and "You"


## Safety and abuse caps

- Model output is untrusted. The model never sets a price, label or acceptance.
- Restricted-intent screening runs before any fan-out; a refused ask reaches nobody.
- The note is untrusted text: plain-text rendering, length cap, and the same
  contact-details check offers use.
- Block checks run both ways at fan-out and again at reply and accept.
- Server-side authorization on every route: the asker alone lists and accepts;
  a helper alone replies to an ask fanned out to them. Everyone else gets 404.
- Rate limits: the per-hour and per-day caps above, plus the standard 429.
- Coarse area only; the area is deleted when the person turns the option off.
- No coordinates, names or free text in logs.

## Must before the flag turns on

Security items. None of these is optional; the flag stays off until each is built and tested.

- Id ownership is checked in SQL, and "not yours" and "malformed" return the identical 404.
- `nbr_` ids are random, never derived from `req_` ids.
- Fan-out runs only after the restricted-intent screen passes, with a test that a refused ask reaches nobody.
- Backend category allowlist for v1, low-risk categories only, tags from `contracts/skills.yaml`:
  `handyman`, `lawn_care`, `moving_help`, `tech_support`, `errands`. Not `plumbing_minor`, `electrical`, `locksmith` or any licence-required tag.
  The owner confirms this list.
- A helper needs a verified phone and an account at least 7 days old.
- Dedupe the same asker, helper and service within 24 hours.
- Accept race: a partial unique index (one accepted reply per request) plus a transaction.
- Scheduled purge: areas older than 14 days; neighbor rows after 30 days.
- Delete the stored area on opt-out, account deletion and ban (ban = provider suspension; no member ban exists).
- Never log latitude, longitude, `service_name`, `note` or distance.
- Never send the note to the model.
- Safety banner copy is written by the owner. It is not written here.
- 18+ attestation stored with a timestamp; area changes limited to once per 24 h and 50 km.

## Later (not v1)

- Report route.
- Quiet hours.
- Push notifications.

## Build order

1. Contract 0.14.0 (this change). Owner approves. Done.
2. V41 migration, preferences route, iOS toggle on "Answer questions nearby". Built, flag off.
3. Fan-out, helper inbox, reply. Built (V42), flag off.
4. Asker list and accept. Built, flag off.
5. Messages after accept (contract 0.15.0), with a separate security review. Built (V43), flag off.
6. Local alerts by polling. Built, flag off. No new backend route: the app polls `GET /v1/neighbors/me/asks`.

## Risks and answers

- Stranger safety: no address or contact moves in v1; step 5 gets its own review.
- Spam to helpers: 3 per hour per helper, 5 helpers per ask, 3 fan-outs per day per asker.
- Harassing an asker with replies: one reply per helper, at most 5 helpers, blocks honored.
- Location privacy: 1 km rounding on the server, 14-day staleness, delete on opt-out.
- Competing with paid providers: neighbor replies sit in a separate list and never
  affect offer ranking or the request status.
- Thin supply early: with few helpers the list is simply empty; the paid flow is unchanged.
- Price disputes: PLUG takes no payment and holds no price; the price is the helper's word.

## Open questions for the owner

1. Answered 2026-12-27: approved, 1 mile (1609 m) radius, 5 helpers, caps as listed above (3 per hour and 10 per day per helper, 3 fan-outs per day per asker).
2. Is a free reply allowed to carry a note with a phone number later (step 5), or
   must all contact stay in-app?
3. Should the asker be told how many neighbors were asked, or only see replies?
4. How long after expiry may a helper still reply (current draft: not at all)?
5. Enable for guests as helpers later, or never?

## Approved copy and allowlist (owner, 2026-12-27)

- Age line: "I’m 18 or older"
- Toggle: "Help neighbors with small jobs"
- Caption: "We keep your approximate area, about 1 km, to find asks near you. Turn this off to delete it."
- Safety banner: "PLUG doesn’t vet neighbors. Meet in public if you can, and nothing is booked until you both agree."
- `area_change_limited` message: "You can change your area once a day, and by up to 50 km. Try again later."
- Category allowlist: `handyman`, `lawn_care`, `moving_help`, `tech_support`, `errands`.

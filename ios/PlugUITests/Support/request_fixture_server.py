#!/usr/bin/env python3
"""Loopback-only synthetic UI-state server. Never a production backend or G2 live evidence.

Run: python3 ios/PlugUITests/Support/request_fixture_server.py [port]
Point RequestScreenshotTests at http://127.0.0.1:18084 (or TEST_RUNNER_PLUG_FIXTURE_URL for another port).
Data comes from the shared contract fixtures; test-only state selection stays outside the app.
The words of the ask choose the state: "clarify", "progress", "empty", "restricted",
"cached", and "line"/"busy" for a place question. Anything else is a service request.
"book" gives live, selectable offers (contract 0.7.x): choosing one makes a pending
reservation that the provider confirms after two polls, or releases with "release", or lets
time out with "timeout"; "cancel" keeps it pending so the asker can cancel it. A provider
whose skill description says "inbox" gets matched requests in every MatchStatus; any other
provider's inbox is empty. "states" in the description also makes the first three inbox loads
slow, rate limited and failing, in that order, for the loading and error screenshots. An optional first argument
sets the port, so two worktrees can each run their own server.
"""
import copy
import json
import re
import sys
import threading
import time
import unicodedata
from datetime import datetime, timedelta, timezone
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from urllib.parse import parse_qs, urlparse

FIXTURES = Path(__file__).resolve().parents[3] / "fixtures"


def fixture(folder, name):
    return json.loads((FIXTURES / folder / (name + ".json")).read_text())


def stamp(value):
    return value.isoformat().replace("+00:00", "Z")


# The shared fixtures are written around this moment; "book" and inbox states move every
# time in them by the same amount, so deadlines are live and their order is kept.
ANCHOR = datetime(2026, 10, 1, 20, 0, tzinfo=timezone.utc)
DATE_TIME = re.compile(r"^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}(\.\d+)?Z$")


def shifted(value, delta):
    if isinstance(value, dict):
        return {key: shifted(item, delta) for key, item in value.items()}
    if isinstance(value, list):
        return [shifted(item, delta) for item in value]
    if isinstance(value, str) and DATE_TIME.match(value):
        return stamp(datetime.fromisoformat(value.replace("Z", "+00:00")) + delta)
    return value


class Handler(BaseHTTPRequestHandler):
    # Two simulators may share this server, so each guest gets its own token and provider
    # profile, and identifiers come from one locked counter.
    requests = {}
    cancel_counts = {}
    asks = {}
    providers = {}
    inbox_modes = {}
    disputed = set()
    inbox_faults = {}
    inboxes = {}
    safety = {}
    scout_tasks = {}
    scout_until = {}
    neighbor_prefs = {}
    neighbor_asks = {}
    neighbor_reply_keys = {}
    neighbor_accepted = {}
    neighbor_threads = {}
    counter = 0
    lock = threading.RLock()

    @staticmethod
    def next_id():
        with Handler.lock:
            Handler.counter += 1
            return Handler.counter

    def caller(self):
        return self.headers.get("Authorization", "")

    def log_message(self, *args):
        pass  # No tokens, prompts or coordinates in logs.

    def respond(self, body, status=200, headers=None):
        data = json.dumps(body).encode()
        self.send_response(status)
        for name, value in (headers or {}).items():
            self.send_header(name, value)
        self.send_header("Content-Type", "application/json")
        self.send_header("Cache-Control", "no-store")
        self.send_header("X-Request-Id", "req_ios-fixture")
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)

    def new_request(self, text, state):
        identifier = f"req_ui-{Handler.next_id()}"
        delta = datetime.now(timezone.utc) - ANCHOR
        request = shifted(fixture("requests.get", state), delta)
        request.update(request_id=identifier, text=text)
        with Handler.lock:
            Handler.requests[identifier] = {"owner": self.caller(), "request": request, "polls": 0, "mode": text.lower(), "delta": delta}
        return copy.deepcopy(request)

    def booking_state(self, identifier, record):
        """The request after an offer was chosen; the provider answers after two polls."""
        if record.get("manual_confirm") or record["request"]["status"] == "confirmed":
            return copy.deepcopy(record["request"])
        record["booking_polls"] += 1
        mode = record["mode"]
        name = "reservation-pending"
        if record["booking_polls"] > 2 and "cancel" not in mode:
            name = "reservation-released" if "release" in mode else "not-confirmed" if "timeout" in mode else "confirmed"
        result = shifted(fixture("requests.get", name), record["delta"])
        result.update(request_id=identifier, text=record["request"]["text"])
        if "rate" in mode and name == "confirmed":
            result["status"] = "completed"
        result["reservation"]["offer_id"] = record["chosen"]
        return result

    def inbox(self):
        with Handler.lock:
            if self.caller() not in Handler.inboxes:
                delta = datetime.now(timezone.utc) - ANCHOR
                items = []
                if Handler.inbox_modes.get(self.caller()):
                    items = shifted(fixture("providers.inbox", "success")["items"], delta)
                    # An offer this provider already sent was chosen and waits for their confirmation.
                    chosen = shifted(fixture("providers.reservation", "confirmed"), delta)
                    chosen.update(match_id="mat_ui-selected", status="selected")
                    chosen["reservation"].update(status="pending", confirm_by=stamp(datetime.now(timezone.utc) + timedelta(minutes=10)))
                    chosen["reservation"].pop("confirmed_at", None)
                    now = datetime.now(timezone.utc)
                    # A second open request, then one item for each settled state.
                    second = dict(items[0], match_id="mat_ui-open2", request_id="req_ui-open2")
                    missed = dict(items[0], match_id="mat_ui-missed", request_id="req_ui-missed", status="expired",
                                  notified_at=stamp(now - timedelta(hours=2)), respond_by=stamp(now - timedelta(hours=2) + timedelta(minutes=5)),
                                  needed_by=stamp(now - timedelta(hours=1)))
                    not_chosen = shifted(fixture("providers.reservation", "released"), delta)
                    not_chosen.update(match_id="mat_ui-notchosen", request_id="req_ui-notchosen")
                    closed = shifted(fixture("providers.reservation", "confirmed"), delta)
                    closed.update(match_id="mat_ui-closed", request_id="req_ui-closed", status="closed")
                    closed["reservation"].pop("confirmed_at", None)
                    closed["reservation"].update(status="canceled", ended_at=closed["reservation"]["created_at"])
                    items = [items[0], second, chosen, items[1], missed, not_chosen, closed]
                Handler.inboxes[self.caller()] = items
            return Handler.inboxes[self.caller()]

    def inbox_item(self, match_id):
        with Handler.lock:
            return next((item for item in self.inbox() if item["match_id"] == match_id), None)

    def send_offer(self, request_id, body):
        note = body.get("note")
        if note and re.search(r"@|https?:|www\.|\d{3}[ -.]?\d{3}[ -.]?\d{4}", note):
            with Handler.lock:
                exists = any(item["request_id"] == request_id and item["status"] == "open" for item in self.inbox())
            if not exists:
                return self.respond(fixture("requests.send-offer", "never-matched"), 404)
            return self.respond(fixture("requests.send-offer", "contact-in-note"), 400)
        with Handler.lock:
            item = next((item for item in self.inbox() if item["request_id"] == request_id and item["status"] == "open"), None)
            if item is None:
                response, status = fixture("requests.send-offer", "never-matched"), 404
            else:
                now = datetime.now(timezone.utc)
                start = datetime.fromisoformat(body["available_at"].replace("Z", "+00:00"))
                offer = fixture("requests.send-offer", "success")
                offer.update(price_cents=body["price_cents"], available_at=body["available_at"],
                             observed_at=stamp(now), expires_at=stamp(max(start, now) + timedelta(minutes=15)))
                if note:
                    offer["note"] = note
                else:
                    offer.pop("note", None)
                item.update(status="offered", offer=offer)
                response, status = copy.deepcopy(offer), 201
        return self.respond(response, status)

    def service_ask(self, ask_id, request):
        return {"ask_id": ask_id, "ask_type": "service_request", "request": request,
                "place_question": None, "clarification": None, "created_at": request["created_at"]}

    def place_ask(self, ask_id, text, status):
        # "no web" in the ask: Unknown with nothing from the web either.
        now = datetime.now(timezone.utc)
        place = {"question_id": ask_id.replace("ask_", "plq_"), "text": text,
                 "place_name": "Walmart on Ben White", "status": status,
                 "progress": {"notified": 3, "opened": 1, "answered": 0}, "answer": None,
                 "web_answer": None, "created_at": stamp(now - timedelta(minutes=1)),
                 "expires_at": stamp(now + timedelta(minutes=9))}
        if status == "unknown" and "mixed replies" in text:
            place["progress"].update(opened=2, answered=2)
        elif status == "unknown" and "no web" not in text:
            # Figure A1 screen 4: what the web says, never promoted above Not verified.
            place["web_answer"] = {"headline": "Usually busy at this hour",
                                   "summary": "Popular-times data says weekday evenings are the busiest. Nobody checked today.",
                                   "source_name": "Synthetic web summary", "retrieved_at": stamp(now - timedelta(minutes=2)),
                                   "truth_label": "not_verified", "verified": False}
        return {"ask_id": ask_id, "ask_type": "place_question", "request": None, "place_question": place,
                "clarification": None, "created_at": place["created_at"]}

    def ask_list(self, query):
        """Contract 0.16.0: the caller's asks that are not bookings, newest first."""
        scope = query.get("scope", ["active"])[0]
        cursor = query.get("cursor", [None])[0]
        limit = int(query.get("limit", ["20"])[0])
        items = []
        with Handler.lock:
            for ask_id, record in reversed(list(Handler.asks.items())):
                if record["owner"] != self.caller():
                    continue
                result = record["result"]
                if result.get("place_question"):
                    # Every synthetic question window is still open.
                    state, bucket = result["place_question"]["status"], "active"
                elif result.get("request"):
                    request = Handler.requests[result["request"]["request_id"]]["request"]
                    if request.get("reservation"):
                        continue
                    state = request["status"]
                    bucket = {"completed": "past", "expired": "past", "canceled": "canceled"}.get(state, "active")
                else:
                    state, bucket = "draft", "active"
                if bucket == scope:
                    items.append({"ask_id": ask_id, "ask_type": result["ask_type"], "text": record["text"],
                                  "state": state, "created_at": result["created_at"]})
        if cursor:
            items = items[next(i for i, item in enumerate(items) if item["ask_id"] == cursor) + 1:]
        body = {"items": items[:limit]}
        if len(items) > limit:
            body["next_cursor"] = items[limit - 1]["ask_id"]
        return body

    def live_check(self, status="asking", code=200):
        return self.respond({"check_id": "chk_fixture", "place_id": "plc_demo", "topic": "busy",
            "status": status, "progress": {"notified": 2, "opened": 1, "answered": 0},
            "expires_at": stamp(datetime.now(timezone.utc) + timedelta(minutes=5)), "result": None}, code)

    def consent(self, accepted="2026-12-29"):
        return {"current_version": "2026-12-29", "accepted_version": accepted,
                "accepted_at": stamp(datetime.now(timezone.utc))}

    def fixture_account(self):
        if self.path.startswith("/scout-fixture/"):
            return {"user_id": "usr_scout-fixture", "type": "apple", "scopes": ["member"]}
        return {"user_id": "usr_ios-fixture", "type": "guest", "scopes": ["guest"]}

    def do_PUT(self):
        body = json.loads(self.rfile.read(int(self.headers.get("Content-Length", "0"))) or b"{}")
        if self.path.startswith("/v1/me/blocks/") or self.path in ("/v1/me/notifications", "/v1/me/privacy"):
            if not self.headers.get("Idempotency-Key") or not body.get("revision"):
                return self.respond({}, 400)
            body["revision"] += 1
            with Handler.lock:
                Handler.safety[self.caller(), self.path] = copy.deepcopy(body)
            return self.respond(body)
        if self.path.removeprefix("/scout-fixture") == "/v1/neighbors/me/preferences":
            return self.put_neighbor(body)
        if self.path != "/scout-fixture/v1/scout/preferences":
            return self.respond({}, 404)
        if body == {"enabled": False}:
            with Handler.lock:
                Handler.scout_until.pop(self.caller(), None)
                Handler.scout_tasks.pop(self.caller(), None)
        elif set(body) == {"enabled", "initials", "latitude", "longitude"} and body["enabled"]:
            with Handler.lock:
                Handler.scout_until[self.caller()] = stamp(datetime.now(timezone.utc) + timedelta(minutes=10))
                Handler.scout_tasks[self.caller()] = [{"task_id": "tsk_demo", "topic": "parking",
                    "place_id": "plc_demo", "place_name": "Market Square",
                    "expires_at": stamp(datetime.now(timezone.utc) + timedelta(minutes=5))}]
        else:
            return self.respond({}, 400)
        return self.respond({"enabled": body["enabled"]})

    def put_neighbor(self, body):
        # Shapes follow fixtures/neighbors.setPreference; the area is rounded to 2 decimals like the server.
        if body == {"help_requests": False}:
            with Handler.lock:
                Handler.neighbor_prefs.pop(self.caller(), None)
            return self.respond(fixture("neighbors.setPreference", "turned-off"))
        if body.get("help_requests") is True and body.get("adult_confirmed") is not True:
            return self.respond(fixture("neighbors.setPreference", "adult-required"), 400)
        valid = (set(body) == {"help_requests", "adult_confirmed", "latitude", "longitude"}
                 and body["help_requests"] is True and body["adult_confirmed"] is True
                 and all(isinstance(body[key], (int, float)) and not isinstance(body[key], bool)
                         for key in ("latitude", "longitude")))
        if not valid:
            return self.respond(fixture("neighbors.setPreference", "validation-error"), 400)
        saved = {"help_requests": True, "latitude": round(body["latitude"], 2),
                 "longitude": round(body["longitude"], 2), "area_updated_at": stamp(datetime.now(timezone.utc))}
        with Handler.lock:
            previous = Handler.neighbor_prefs.get(self.caller())
            changed = previous is not None and (previous["latitude"], previous["longitude"]) != (saved["latitude"], saved["longitude"])
            if not changed:
                Handler.neighbor_prefs[self.caller()] = saved
        if changed:
            limited = fixture("neighbors.setPreference", "area-change-limited")
            return self.respond(limited, 429, {"Retry-After": str(limited["error"]["retry_after_seconds"])})
        return self.respond(saved)

    def helper_asks(self):
        """The caller's neighbor asks, or None until they opted in. Shapes follow fixtures/neighbors.listAsks."""
        with Handler.lock:
            if self.caller() not in Handler.neighbor_prefs:
                return None
            if self.caller() not in Handler.neighbor_asks:
                expires = stamp(datetime.now(timezone.utc) + timedelta(minutes=30))
                items = fixture("neighbors.listAsks", "success")["items"]
                for item in items:
                    item["expires_at"] = expires
                Handler.neighbor_asks[self.caller()] = items
            return Handler.neighbor_asks[self.caller()]

    def get_neighbor_asks(self):
        items = self.helper_asks()
        if items is None:
            return self.respond(fixture("neighbors.listAsks", "empty"))
        with Handler.lock:
            return self.respond({"items": copy.deepcopy(items)})

    def post_neighbor_reply(self, ask_id, body):
        invalid = fixture("neighbors.reply", "validation-error")
        key, price, note = self.headers.get("Idempotency-Key"), body.get("price_cents"), body.get("note")
        if (not key or "price_cents" not in body or set(body) - {"price_cents", "note"}
                or (price is not None and (not isinstance(price, int) or isinstance(price, bool) or price < 1))):
            return self.respond(invalid, 400)
        if price is not None and price > 500000:
            return self.respond(fixture("neighbors.reply", "price-too-high"), 400)
        if note is not None and (not isinstance(note, str) or len(note) > 200):
            invalid["error"]["details"][0]["field"] = "note"
            return self.respond(invalid, 400)
        if note and re.search(r"@|https?:|www\.|\d{7,}|\d{3}[ -.]?\d{3}[ -.]?\d{4}", note):
            return self.respond(fixture("neighbors.reply", "note-contact-details"), 400)
        items = self.helper_asks()
        with Handler.lock:
            ask = next((item for item in items or [] if item["ask_id"] == ask_id), None)
            if ask is None:
                return self.respond(fixture("neighbors.reply", "not-found"), 404)
            # A key belongs to the caller, so using it for another ask is a different request too.
            prior = Handler.neighbor_reply_keys.get((self.caller(), key))
            if prior is not None:
                if prior[0] != (ask_id, body):
                    return self.respond(fixture("requests.send-offer", "idempotency-conflict"), 409)
                return self.respond(prior[1], 201)
            if ask["replied"]:
                return self.respond(fixture("neighbors.reply", "already-replied"), 409)
            reply = fixture("neighbors.reply", "success")
            reply.update(price_cents=price, replied_at=stamp(datetime.now(timezone.utc)))
            if note:
                reply["note"] = note
            else:
                reply.pop("note", None)
            ask.update(replied=True, reply_id=reply["reply_id"])
            Handler.neighbor_reply_keys[self.caller(), key] = ((ask_id, body), reply)
        return self.respond(reply, 201)

    def neighbor_replies_for(self, identifier):
        """Replies to an owned request: fixtures/requests.neighbor-replies, initials only once accepted."""
        record = Handler.requests.get(identifier)
        if record is None or record.get("owner") != self.caller():
            return None
        accepted = Handler.neighbor_accepted.get(identifier)
        items = fixture("requests.neighbor-replies", "success")["items"]
        return [dict(item, accepted=True, initials="AB" if item["reply_id"].endswith("3D") else "CD")
                if item["reply_id"] == accepted else item for item in items]

    def get_neighbor_replies(self, identifier):
        with Handler.lock:
            items = self.neighbor_replies_for(identifier)
        if items is None:
            return self.respond(fixture("requests.neighbor-replies", "not-found"), 404)
        return self.respond({"items": items})

    def accept_neighbor(self, identifier, reply_id):
        if not self.headers.get("Idempotency-Key"):
            return self.respond(fixture("requests.neighbor-accept", "validation-error"), 400)
        with Handler.lock:
            items = self.neighbor_replies_for(identifier)
            chosen = next((item for item in items or [] if item["reply_id"] == reply_id), None)
            if chosen is None:
                return self.respond(fixture("requests.neighbor-accept", "not-found"), 404)
            previous = Handler.neighbor_accepted.get(identifier)
            if previous not in (None, reply_id):
                return self.respond(fixture("requests.neighbor-accept", "already-accepted"), 409)
            Handler.neighbor_accepted[identifier] = reply_id
            items = self.neighbor_replies_for(identifier)
            chosen = next(item for item in items if item["reply_id"] == reply_id)
        return self.respond(chosen)

    def thread_for(self, reply_id):
        """The caller's thread for an accepted reply on a request they own, or None (uniform 404)."""
        owned = any(accepted == reply_id and Handler.requests.get(identifier, {}).get("owner") == self.caller()
                    for identifier, accepted in Handler.neighbor_accepted.items())
        if not owned:
            return None
        # Every request gets the same fixture reply ids, so a thread belongs to a caller as well.
        return Handler.neighbor_threads.setdefault((self.caller(), reply_id), {"items": [], "closed": False, "keys": {}})

    def get_neighbor_messages(self, reply_id, after):
        # Shapes follow fixtures/neighbors.messages.
        with Handler.lock:
            thread = self.thread_for(reply_id)
            if thread is None:
                return self.respond(fixture("neighbors.messages", "not-found"), 404)
            items = thread["items"]
            if after is not None:
                ids = [item["message_id"] for item in items]
                if after not in ids:
                    return self.respond(fixture("neighbors.messages", "validation-error"), 400)
                items = items[ids.index(after) + 1:]
            response = {"items": copy.deepcopy(items), "closed": thread["closed"]}
        return self.respond(response)

    def send_neighbor_message(self, reply_id, body):
        # Shapes follow fixtures/neighbors.sendMessage.
        key = self.headers.get("Idempotency-Key")
        text = body.get("body")
        # Control characters and line separators are refused, like the server; joined emoji (Cf) are allowed.
        if (not key or set(body) != {"body"} or not isinstance(text, str) or not text.strip() or len(text) > 500
                or any(unicodedata.category(character) in ("Cc", "Zl", "Zp") for character in text)):
            return self.respond(fixture("neighbors.sendMessage", "validation-error"), 400)
        if re.search(r"@|https?:|www\.|\d{3}[ -.]?\d{3}[ -.]?\d{4}", text):
            return self.respond(fixture("neighbors.sendMessage", "contact-details"), 400)
        with Handler.lock:
            thread = self.thread_for(reply_id)
            if thread is None:
                return self.respond(fixture("neighbors.sendMessage", "not-found"), 404)
            if key in thread["keys"]:
                if thread["keys"][key]["body"] != text:
                    return self.respond(fixture("requests.send-offer", "idempotency-conflict"), 409)
                return self.respond(copy.deepcopy(thread["keys"][key]), 201)
            if thread["closed"]:
                return self.respond(fixture("neighbors.sendMessage", "messages-closed"), 409)
            message = {"message_id": "nmg_ui-%d" % Handler.next_id(), "sender_role": "asker", "body": text,
                       "created_at": stamp(datetime.now(timezone.utc))}
            thread["items"].append(message)
            thread["keys"][key] = message
        return self.respond(copy.deepcopy(message), 201)

    def close_neighbor_messages(self, reply_id):
        with Handler.lock:
            thread = self.thread_for(reply_id)
            if thread is None:
                return self.respond(fixture("neighbors.closeMessages", "not-found"), 404)
            thread["closed"] = True
        self.send_response(204)
        self.send_header("X-Request-Id", "req_ios-fixture")
        self.end_headers()

    def do_DELETE(self):
        path = urlparse(self.path).path.removeprefix("/scout-fixture")
        if path == "/v1/me":
            self.send_response(204)
            self.send_header("Cache-Control", "no-store")
            self.send_header("X-Request-Id", "req_ios-fixture")
            self.end_headers()
            return
        return self.respond({}, 404)

    def do_POST(self):
        body = json.loads(self.rfile.read(int(self.headers.get("Content-Length", "0"))) or b"{}")
        path = urlparse(self.path).path.removeprefix("/scout-fixture").removeprefix("/closed-fixture").removeprefix("/old-consent-fixture")
        # Test harness only — never present in production.
        if path.startswith("/__test/confirm/"):
            identifier = path.removeprefix("/__test/confirm/")
            with Handler.lock:
                record = Handler.requests.get(identifier)
                if record is None:
                    response, status = {"error": "not_found"}, 404
                elif record["request"]["status"] != "user_selected" or not record["request"].get("reservation"):
                    response, status = {"error": "not_pending", "status": record["request"]["status"]}, 409
                else:
                    now = stamp(datetime.now(timezone.utc))
                    updated = copy.deepcopy(record["request"])
                    updated["status"] = "confirmed"
                    updated["next_action"] = "show_result"
                    updated["updated_at"] = now
                    updated.pop("poll_after_seconds", None)
                    updated["reservation"]["status"] = "confirmed"
                    updated["reservation"]["confirmed_at"] = now
                    updated["reservation"].pop("ended_at", None)
                    record["request"] = updated
                    record["manual_confirm"] = True
                    response, status = copy.deepcopy(updated), 200
            return self.respond(response, status)
        if path == "/v1/reports":
            if not self.headers.get("Idempotency-Key") or not body.get("reference_id") or body.get("subject") != "interaction":
                return self.respond({}, 400)
            return self.respond(fixture("account.Report", "success"), 201)
        if path == "/v1/ratings/rat_demo/disputes":
            if not self.headers.get("Idempotency-Key") or not body.get("reason"):
                return self.respond({}, 400)
            with Handler.lock:
                Handler.disputed.add(self.caller())
            return self.respond({"case_id": "case_demo", "status": "received"})
        if path == "/v1/scout/tasks/tsk_demo/answer":
            if body != {"topic": "parking", "option": "easy"} or not self.headers.get("Idempotency-Key"):
                return self.respond({}, 400)
            with Handler.lock:
                Handler.scout_tasks.pop(self.caller(), None)
            return self.respond({"task_id": "tsk_demo", "outcome": "accepted", "credits_awarded": 1}, 201)
        if path == "/v1/live-checks":
            return self.live_check(code=201)
        if path == "/v1/live-checks/chk_fixture/stop":
            return self.live_check("stopped")
        if path == "/v1/auth/phone/start":
            return self.respond(fixture("auth.phone.start", "unavailable"), 503)
        if path == "/v1/auth/logout":
            self.send_response(204)
            self.end_headers()
            return
        if path == "/v1/auth/guest":
            now = datetime.now(timezone.utc)
            guest = Handler.next_id()
            return self.respond({"access_token": f"pat_fixture-{guest}", "refresh_token": f"prt_fixture-{guest}",
                "access_token_expires_at": stamp(now + timedelta(hours=1)),
                "refresh_token_expires_at": stamp(now + timedelta(days=1)),
                "account": self.fixture_account(),
                "consent": self.consent("2026-09-01") if self.path.startswith("/old-consent-fixture/") else self.consent()}, 201)
        if path == "/v1/me/consent":
            if body != {"version": "2026-12-29"}:
                return self.respond({}, 400)
            return self.respond(self.consent())
        if path == "/v1/asks":
            text = body["text"]
            mode = text.lower()
            if "uncertain draft" in mode:
                return self.respond(fixture("requests.get", "transient-error"), 500)
            if "restricted" in mode:
                return self.respond(fixture("asks.create", "restricted-intent"), 422)
            ask_id = f"ask_ui-{Handler.next_id()}"
            if "clarify" in mode:
                result = fixture("asks.create", "clarification")
                result["created_at"] = stamp(datetime.now(timezone.utc))
                result["ask_id"] = ask_id
                with Handler.lock:
                    Handler.asks[ask_id] = {"text": text, "result": copy.deepcopy(result), "polls": 0, "owner": self.caller()}
                return self.respond(result, 201)
            if mode == "is parking easy at market square right now?":
                result = self.place_ask(ask_id, text, "unknown")
                result["place_question"].update(place_name="Market Square", web_answer=None,
                    progress={"notified": 0, "opened": 0, "answered": 0},
                    live_context={"topic": "parking", "places": [
                        {"place_id": "plc_north", "name": "Market Square · North"},
                        {"place_id": "plc_south", "name": "Market Square · South"}]})
                with Handler.lock:
                    Handler.asks[ask_id] = {"text": text, "result": copy.deepcopy(result), "polls": 0, "owner": self.caller()}
                return self.respond(result, 201)
            short_answer = mode == "how long is the line at walmart on ben white?"
            if "answered place" in mode or short_answer or mode == "how long is the line at market square?":
                result = fixture("asks.get", "answered")
                result["ask_id"] = ask_id
                place = result["place_question"]
                now = datetime.now(timezone.utc)
                place.update(text=text, created_at=stamp(now - timedelta(minutes=1)),
                             expires_at=stamp(now + timedelta(minutes=9)))
                if mode == "how long is the line at market square?":
                    place["place_name"] = "Market Square"
                lifetime = 12 if short_answer else 300
                place["answer"]["expires_at"] = stamp(now + timedelta(seconds=lifetime))
                for index, source in enumerate(place["answer"]["sources"]):
                    source["answered_at"] = stamp(now - timedelta(minutes=index + 1))
                with Handler.lock:
                    Handler.asks[ask_id] = {"text": text, "result": copy.deepcopy(result), "polls": 0, "owner": self.caller()}
                return self.respond(result, 201)
            if "line" in mode or "busy" in mode:
                result = self.place_ask(ask_id, text, "asking")
                with Handler.lock:
                    Handler.asks[ask_id] = {"text": text, "result": copy.deepcopy(result), "polls": 0, "owner": self.caller()}
                return self.respond(result, 201)
            result = self.service_ask(ask_id, self.new_request(text, "submitted"))
            with Handler.lock:
                Handler.asks[ask_id] = {"text": text, "result": copy.deepcopy(result), "polls": 0, "owner": self.caller()}
            return self.respond(result, 201)
        if path.startswith("/v1/asks/") and path.endswith("/clarifications"):
            parts = path.split("/")
            if len(parts) < 4 or not parts[3]:
                return self.respond({}, 404)
            ask_id = parts[3]
            with Handler.lock:
                record = Handler.asks.get(ask_id)
                if record is None:
                    return self.respond({}, 404)
                result = self.service_ask(ask_id, self.new_request(record["text"], "submitted"))
                record["result"] = copy.deepcopy(result)
            return self.respond(result)
        if path == "/v1/providers/skills/propose":
            if "inbox" in body.get("description", "").lower():
                with Handler.lock:
                    Handler.inbox_modes[self.caller()] = True
                    if "states" in body.get("description", "").lower():
                        Handler.inbox_faults[self.caller()] = ["slow", "rate", "error"]
            if body.get("description") == "Wig install":
                return self.respond({"error": {"code": "temporarily_unavailable", "message": "Suggestions unavailable", "request_id": "req_ios-fixture"}}, 503)
            return self.respond(fixture("providers.propose", "success"))
        if path == "/v1/providers/skills":
            profile = fixture("providers.skills", "success")
            known = {skill["tag"]: skill for skill in fixture("providers.propose", "success")["skills"]}
            now = datetime.now(timezone.utc)
            profile.update(
                user_id=self.fixture_account()["user_id"],
                skills=[known.get(tag, {"tag": tag, "display": tag.replace("_", " ").capitalize(),
                                        "requires_licence": False}) for tag in body["skill_tags"]],
                travel_radius_m=body["travel_radius_m"],
                availability=body["availability"],
                accepting=body.get("accepting", True),
                licence_on_file=bool(body.get("licence_ref")),
                created_at=stamp(now),
                custom_skills=[label[:1].upper() + label[1:] for label in body.get("custom_skills") or []],
            )
            business = body.get("business")
            if isinstance(business, dict) and business:
                profile["business"] = business
            else:
                profile.pop("business", None)
            with Handler.lock:
                Handler.providers[self.caller()] = copy.deepcopy(profile)
            return self.respond(profile)
        if path.startswith("/v1/providers/me/inbox/"):
            parts = path.split("/")
            if len(parts) < 6 or not parts[5]:
                return self.respond({}, 404)
            with Handler.lock:
                if self.caller() not in Handler.providers:
                    response, status = fixture("providers.inbox", "not-a-provider"), 404
                else:
                    item = self.inbox_item(parts[5])
                    if item is None:
                        response, status = fixture("providers.decline", "not-found"), 404
                    elif path.endswith("/decline"):
                        if item["status"] not in ("open", "declined"):
                            response, status = fixture("providers.decline", "request-closed"), 409
                        else:
                            item["status"] = "declined"
                            response, status = copy.deepcopy(item), 200
                    elif path.endswith("/reservation"):
                        now = stamp(datetime.now(timezone.utc))
                        if item["status"] != "selected":
                            response, status = fixture("providers.reservation", "no-reservation"), 409
                        elif body["decision"] == "confirm":
                            item["status"] = "confirmed"
                            item["reservation"].update(status="confirmed", confirmed_at=now)
                            response, status = copy.deepcopy(item), 200
                        else:
                            item["status"] = "not_chosen"
                            item["reservation"].update(status="released", ended_at=now)
                            response, status = copy.deepcopy(item), 200
                    else:
                        response, status = {}, 404
            return self.respond(response, status)
        parts = path.split("/")
        if len(parts) == 7 and parts[:3] == ["", "v1", "neighbors"] and parts[3:5] == ["me", "asks"] and parts[6] == "reply":
            return self.post_neighbor_reply(parts[5], body)
        if len(parts) == 7 and parts[:3] == ["", "v1", "requests"] and parts[4] == "neighbor-replies" and parts[6] == "accept":
            return self.accept_neighbor(parts[3], parts[5])
        if len(parts) in (6, 7) and parts[:4] == ["", "v1", "neighbors", "replies"] and parts[5] == "messages":
            if len(parts) == 6:
                return self.send_neighbor_message(parts[4], body)
            if parts[6] == "close":
                return self.close_neighbor_messages(parts[4])
        if len(parts) < 4 or parts[1] != "v1" or parts[2] != "requests" or not parts[3]:
            return self.respond({}, 404)
        identifier = parts[3]
        if path.endswith("/offers"):
            return self.send_offer(identifier, body)
        if path.endswith("/messages"):
            with Handler.lock:
                record = Handler.requests.get(identifier)
                if record is None:
                    response, status = fixture("requests.cancel", "not-found"), 404
                elif record["request"]["status"] != "confirmed":
                    response, status = fixture("requests.messages", "messages-closed"), 409
                else:
                    kind = body.get("kind", "text")
                    text = str(body.get("body", "")).strip()
                    if not text or len(text) > 500 or kind not in ("text", "arrival_status", "address_share"):
                        response, status = fixture("requests.messages", "validation-error"), 400
                    else:
                        msg = {
                            "message_id": f"msg_ui-{Handler.next_id()}",
                            "sender_role": "customer",
                            "kind": kind,
                            "body": text,
                            "created_at": stamp(datetime.now(timezone.utc)),
                        }
                        record.setdefault("messages", []).append(msg)
                        response, status = copy.deepcopy(msg), 201
            return self.respond(response, status)
        if path.endswith("/rating"):
            with Handler.lock:
                record = Handler.requests.get(identifier)
                if record is None:
                    response, status = fixture("requests.cancel", "not-found"), 404
                elif record["request"]["status"] != "completed" or "rating" in record:
                    response, status = fixture("requests.select", "not-selectable"), 409
                else:
                    record["rating"] = {"rating_id": "rat_demo", "status": "submitted"}
                    response, status = copy.deepcopy(record["rating"]), 200
            return self.respond(response, status)
        if path.endswith("/select"):
            with Handler.lock:
                record = Handler.requests.get(identifier)
                if record is None:
                    response, status = fixture("requests.cancel", "not-found"), 404
                elif record["request"]["status"] == "user_selected":
                    response, status = fixture("requests.select", "already-selected"), 409
                elif record["request"]["status"] != "ranked":
                    response, status = fixture("requests.select", "not-selectable"), 409
                else:
                    record.update(chosen=body["offer_id"], booking_polls=0)
                    result = shifted(fixture("requests.select", "success"), record["delta"])
                    result.update(request_id=identifier, text=record["request"]["text"])
                    result["reservation"]["offer_id"] = body["offer_id"]
                    record["request"] = result
                    response, status = copy.deepcopy(result), 200
            return self.respond(response, status)
        if path.endswith("/cancel"):
            expected_state = self.headers.get("If-Booking-State")
            with Handler.lock:
                record = Handler.requests.get(identifier)
                if record is None:
                    response, status = fixture("requests.cancel", "not-found"), 404
                elif record.get("owner") != self.caller():
                    response, status = fixture("requests.cancel", "ownership-denied"), 404
                elif expected_state is not None and expected_state not in ("none", "pending", "confirmed"):
                    response, status = fixture("requests.cancel", "invalid-booking-state"), 400
                else:
                    Handler.cancel_counts[identifier] = Handler.cancel_counts.get(identifier, 0) + 1
                    if record["request"]["status"] == "canceled":
                        response, status = copy.deepcopy(record["request"]), 200
                    else:
                        req_status = record["request"]["status"]
                        actual_state = "pending" if req_status == "user_selected" else "confirmed" if req_status == "confirmed" else "none"
                        if expected_state is not None and expected_state != actual_state:
                            response, status = fixture("requests.cancel", "booking-changed"), 409
                        else:
                            result = shifted(fixture("requests.get", "canceled"), record["delta"])
                            result.update(request_id=identifier, text=record["request"]["text"])
                            reservation = record["request"].get("reservation")
                            if reservation and reservation["status"] in ("pending", "confirmed"):
                                canceled_res = dict(reservation, status="canceled",
                                                    ended_at=stamp(datetime.now(timezone.utc)))
                                canceled_res.pop("confirmed_at", None)
                                result["reservation"] = canceled_res
                            record["request"] = result
                            response, status = copy.deepcopy(result), 200
            return self.respond(response, status)
        self.respond({}, 404)

    def do_GET(self):
        path = urlparse(self.path).path.removeprefix("/scout-fixture").removeprefix("/closed-fixture").removeprefix("/old-consent-fixture")
        # Test harness only — never present in production.
        if path.startswith("/__test/cancel-count/"):
            identifier = path.removeprefix("/__test/cancel-count/")
            with Handler.lock:
                count = sum(Handler.cancel_counts.values()) if identifier == "all" else Handler.cancel_counts.get(identifier, 0)
            return self.respond({"request_id": identifier, "count": count})
        if path == "/__test/latest-request":
            with Handler.lock:
                latest = next(reversed(Handler.requests.items()), None)
                if latest is None:
                    response, status = {"error": "not_found"}, 404
                else:
                    response, status = {"request_id": latest[0], "status": latest[1]["request"]["status"]}, 200
            return self.respond(response, status)
        with Handler.lock:
            saved_safety = copy.deepcopy(Handler.safety.get((self.caller(), path)))
        if saved_safety is not None:
            return self.respond(saved_safety)
        if path.startswith("/v1/me/blocks/"):
            return self.respond({"blocked": False, "revision": 1})
        if path == "/v1/me/notifications":
            return self.respond(fixture("account.Preferences", "success"))
        if path == "/v1/me/privacy":
            return self.respond(fixture("account.Privacy", "success"))
        if path == "/v1/neighbors/me/preferences":
            with Handler.lock:
                saved = copy.deepcopy(Handler.neighbor_prefs.get(self.caller()))
            return self.respond(saved or fixture("neighbors.getPreference", "off"))
        if path == "/v1/neighbors/me/asks":
            return self.get_neighbor_asks()
        parts = path.split("/")
        if len(parts) == 6 and parts[:4] == ["", "v1", "neighbors", "replies"] and parts[5] == "messages":
            after = parse_qs(urlparse(self.path).query).get("after", [None])[0]
            return self.get_neighbor_messages(parts[4], after)
        if path.startswith("/v1/requests/") and path.endswith("/neighbor-replies") and len(path.split("/")) == 5:
            return self.get_neighbor_replies(path.split("/")[3])
        if path == "/v1/scout/preferences":
            with Handler.lock:
                available_until = Handler.scout_until.get(self.caller())
            return self.respond({"available_until": available_until})
        if path == "/v1/scout/tasks":
            with Handler.lock:
                tasks = copy.deepcopy(Handler.scout_tasks.get(self.caller(), []))
            return self.respond({"tasks": tasks})
        if path == "/v1/live-checks/places":
            return self.respond({"places": [{"place_id": "plc_demo", "name": "Market Square"},
                                             {"place_id": "plc_east", "name": "East Market"}]})
        if path == "/v1/live-checks/trends":
            if parse_qs(urlparse(self.path).query).get("topic") == ["busy"]:
                return self.respond({"hours": []})
            return self.respond({"hours": [{"hour_utc": hour, "option": value} for hour, value in enumerate(
                ["16-30", "11-15", "6-10", "1-5", "none", "none", "none", "none", "none", "none", "none", "none",
                 "none", "1-5", "1-5", "1-5", "6-10", "6-10", "11-15", "11-15", "16-30", "16-30", "31+", "31+"])]})
        if path == "/v1/now":
            query = parse_qs(urlparse(self.path).query)
            if query.get("place_id") == ["plc_demo"] and query.get("topic") == ["line"]:
                now = datetime.now(timezone.utc)
                return self.respond({"status": "answered", "web_answer": None, "answer": {
                    "value": "1–5 min", "summary": "Two people reported this.", "truth_label": "confirmed",
                    "expires_at": stamp(now + timedelta(seconds=55)),
                    "sources": [{"initials": name, "answered_at": stamp(now - timedelta(seconds=60))}
                                for name in ["AB", "CD"]]}})
            if query.get("place_id") == ["plc_east"] and query.get("topic") == ["busy"]:
                now = datetime.now(timezone.utc)
                return self.respond({"status": "answered", "web_answer": None, "answer": {
                    "value": "Quiet", "summary": "One person reported this.", "truth_label": "confirmed",
                    "expires_at": stamp(now + timedelta(seconds=100)),
                    "sources": [{"initials": "AB", "answered_at": stamp(now - timedelta(seconds=20))}]}})
            return self.respond({"status": "unknown", "answer": None, "web_answer": None})
        if path == "/v1/live-checks/chk_fixture":
            if self.path.startswith("/closed-fixture/"):
                now = datetime.now(timezone.utc)
                return self.respond({"check_id": "chk_fixture", "place_id": "plc_demo", "topic": "busy",
                    "status": "closed", "progress": {"notified": 2, "opened": 1, "answered": 0},
                    "expires_at": stamp(now - timedelta(seconds=1)), "result": {"status": "unknown",
                    "answer": None, "web_answer": {"headline": "Usually quiet in the afternoon",
                    "summary": "This is a published pattern, not a live crowd count.",
                    "source_name": "Synthetic market guide", "retrieved_at": stamp(now - timedelta(minutes=4)),
                    "truth_label": "not_verified", "verified": False}}})
            return self.live_check()
        if path == "/v1/asks":
            return self.respond(self.ask_list(parse_qs(urlparse(self.path).query)))
        if path == "/v1/bookings":
            query = parse_qs(urlparse(self.path).query)
            scope = query.get("scope", ["active"])[0]
            scopes = {
                "active": ("user_selected", "confirmed"),
                "past": ("completed", "expired"),
                "canceled": ("canceled",),
                "all": ("user_selected", "confirmed", "completed", "expired", "canceled"),
            }
            allowed = scopes.get(scope)
            if allowed is None:
                return self.respond({"error": {"code": "validation_failed", "message": "Invalid scope", "request_id": "req_ios-fixture"}}, 400)
            raw_limit = query.get("limit", ["20"])[0]
            if not raw_limit.isdigit() or not (1 <= int(raw_limit) <= 20):
                return self.respond({"error": {"code": "validation_failed", "message": "Invalid limit", "request_id": "req_ios-fixture"}}, 400)
            limit = int(raw_limit)
            cursor = query.get("cursor", [None])[0]
            items = []
            with Handler.lock:
                snapshot = list(reversed(list(Handler.requests.values())))
                for record in snapshot:
                    request = record["request"]
                    if record.get("owner") != self.caller() or request["status"] not in allowed:
                        continue
                    reservation = request.get("reservation")
                    if not reservation:
                        continue
                    offers = shifted(fixture("requests.offers", "sms-and-app"), record["delta"])["offers"]
                    offer = next((o for o in offers if o["offer_id"] == reservation["offer_id"] and o.get("source") != "seed"), None)
                    if offer is None:
                        continue
                    items.append({"request": copy.deepcopy(request), "offer": offer})
            if cursor:
                idx = next((i for i, item in enumerate(items) if item["request"]["reservation"]["reservation_id"] == cursor), None)
                if idx is None:
                    return self.respond({"error": {"code": "validation_failed", "message": "Invalid cursor", "request_id": "req_ios-fixture"}}, 400)
                items = items[idx + 1:]
            page = items[:limit]
            body = {"items": page}
            if len(items) > limit:
                body["next_cursor"] = page[-1]["request"]["reservation"]["reservation_id"]
            return self.respond(body)
        if path == "/v1/me":
            return self.respond({
                "account": self.fixture_account(),
                "consent": self.consent()})
        if path == "/health":
            return self.respond({"status": "UP", "version": "synthetic-ui-fixtures"})
        if path == "/v1/me/reputation/v2":
            delta = datetime.now(timezone.utc) - ANCHOR
            with Handler.lock:
                held = self.caller() in Handler.disputed
            score = {"state": "scored", "value": 95 if held else 85, "completed_jobs": 25}
            return self.respond({"version": "v2", "overall": score, "skills": {"braids": score},
                                 "verified": True, "updated_at": shifted(stamp(ANCHOR), delta)})
        if path == "/v1/providers/me/ratings":
            delta = datetime.now(timezone.utc) - ANCHOR
            with Handler.lock:
                held = self.caller() in Handler.disputed
            query = parse_qs(urlparse(self.path).query)
            reviews = [{"rating_id": "rat_demo", "submitted_at": shifted(stamp(ANCHOR), delta), "score": 55,
                        "review": None if held else "I booked a different service.",
                        "can_dispute": not held, "status": "held" if held else "published"}]
            for n in range(1, 11):
                reviews.append({"rating_id": f"rat_old{n}",
                                "submitted_at": shifted(stamp(ANCHOR - timedelta(days=n)), delta),
                                "score": 90, "review": f"Earlier booking {n}", "status": "published", "can_dispute": False})
            if query.get("cursor") == ["rat_old9"]:
                return self.respond(reviews[10:])
            return self.respond(reviews[:int(query.get("limit", ["50"])[0])])
        if path == "/v1/providers/me":
            with Handler.lock:
                profile = copy.deepcopy(Handler.providers.get(self.caller()))
            if profile is None:
                return self.respond(fixture("providers.me", "not-a-provider"), 404)
            return self.respond(profile)
        if path == "/v1/providers/me/inbox":
            with Handler.lock:
                if self.caller() not in Handler.providers:
                    return self.respond(fixture("providers.inbox", "not-a-provider"), 404)
                faults = Handler.inbox_faults.get(self.caller())
                fault = faults.pop(0) if faults else None
            if fault == "slow":
                time.sleep(4)
            elif fault == "rate":
                return self.respond(fixture("providers.inbox", "rate-limited"), 429)
            elif fault == "error":
                return self.respond(fixture("providers.inbox", "transient-error"), 500)
            with Handler.lock:
                if self.caller() not in Handler.providers:
                    return self.respond(fixture("providers.inbox", "not-a-provider"), 404)
                items = copy.deepcopy(self.inbox())
            return self.respond({"items": items, "notifications_per_hour": 4})
        if path.startswith("/v1/asks/"):
            parts = path.split("/")
            if len(parts) < 4 or not parts[3]:
                return self.respond({}, 404)
            ask_id = parts[3]
            with Handler.lock:
                record = Handler.asks.get(ask_id)
                if record is None:
                    return self.respond({}, 404)
                record["polls"] += 1
                result = record["result"]
                if result.get("place_question") and result["place_question"]["status"] == "asking" and record["polls"] > 1:
                    record["result"] = result = self.place_ask(ask_id, record["text"], "unknown")
                response = copy.deepcopy(result)
            return self.respond(response)
        parts = path.split("/")
        if len(parts) < 4 or parts[1] != "v1" or parts[2] != "requests" or not parts[3]:
            return self.respond({}, 404)
        identifier = parts[3]
        with Handler.lock:
            record = Handler.requests.get(identifier)
            if record is None:
                response, status = fixture("requests.cancel", "not-found"), 404
            elif path.endswith("/messages"):
                response, status = {"messages": copy.deepcopy(record.get("messages", []))}, 200
            elif path.endswith("/rating"):
                if "rating" not in record:
                    response, status = fixture("providers.decline", "not-found"), 404
                else:
                    response, status = copy.deepcopy(record["rating"]), 200
            elif path.endswith("/offers"):
                if "book" in record["mode"]:
                    result = shifted(fixture("requests.offers", "sms-and-app"), record["delta"])
                    if record["request"].get("reservation", {}).get("status") in ("released", "timed_out"):
                        result["offers"] = [offer for offer in result["offers"] if offer["offer_id"] != record["chosen"]]
                    result["request_id"] = identifier
                    response, status = result, 200
                else:
                    result = fixture("requests.offers", "business-profile" if "business" in record["mode"] else "success")
                    if "sorting" in record["mode"]:
                        result["offers"].reverse()
                    result["request_id"] = identifier
                    response, status = result, 200
            elif record["request"]["status"] in ("draft", "canceled", "expired"):
                response, status = copy.deepcopy(record["request"]), 200
            elif record.get("chosen"):
                if record["request"]["status"] == "user_selected":
                    record["request"] = self.booking_state(identifier, record)
                response, status = copy.deepcopy(record["request"]), 200
            else:
                record["polls"] += 1
                mode = record["mode"]
                if "cached" in mode and record["polls"] > 1:
                    response, status = fixture("requests.get", "transient-error"), 500
                else:
                    if "empty" in mode:
                        # A no-coverage response must never briefly advertise sample offers.
                        state = "empty"
                    elif "progress" in mode or record["polls"] < 2:
                        state = "awaiting-responses"
                    else:
                        state = "success"
                    if "cached" in mode:
                        state = "success"
                    result = shifted(fixture("requests.get", state), record["delta"])
                    result.update(request_id=identifier, text=record["request"]["text"])
                    record["request"] = result
                    response, status = copy.deepcopy(result), 200
        self.respond(response, status)


if __name__ == "__main__":
    ThreadingHTTPServer(("127.0.0.1", int(sys.argv[1]) if len(sys.argv) > 1 else 18084), Handler).serve_forever()

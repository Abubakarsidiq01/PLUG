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
import json
import re
import sys
import threading
import time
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
    asks = {}
    providers = {}
    inbox_modes = {}
    disputed = set()
    inbox_faults = {}
    inboxes = {}
    safety = {}
    scout_tasks = {}
    scout_until = {}
    counter = 0
    lock = threading.Lock()

    @staticmethod
    def next_id():
        with Handler.lock:
            Handler.counter += 1
            return Handler.counter

    def caller(self):
        return self.headers.get("Authorization", "")

    def log_message(self, *args):
        pass  # No tokens, prompts or coordinates in logs.

    def respond(self, body, status=200):
        data = json.dumps(body).encode()
        self.send_response(status)
        self.send_header("Content-Type", "application/json")
        self.send_header("X-Request-Id", "req_ios-fixture")
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)

    def new_request(self, text, state):
        identifier = f"req_ui-{Handler.next_id()}"
        delta = datetime.now(timezone.utc) - ANCHOR
        request = fixture("requests.get", state)
        if "book" in text.lower():
            request = shifted(request, delta)
        request.update(request_id=identifier, text=text)
        Handler.requests[identifier] = {"request": request, "polls": 0, "mode": text.lower(), "delta": delta}
        return request

    def booking_state(self, identifier, record):
        """The request after an offer was chosen; the provider answers after two polls."""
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
        return next((item for item in self.inbox() if item["match_id"] == match_id), None)

    def send_offer(self, request_id, body):
        item = next((item for item in self.inbox() if item["request_id"] == request_id and item["status"] == "open"), None)
        if item is None:
            return self.respond(fixture("requests.send-offer", "never-matched"), 404)
        note = body.get("note")
        if note and re.search(r"@|https?:|www\.|\d{3}[ -.]?\d{3}[ -.]?\d{4}", note):
            return self.respond(fixture("requests.send-offer", "contact-in-note"), 400)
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
        return self.respond(offer, 201)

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
        if status == "unknown" and "no web" not in text:
            # Figure A1 screen 4: what the web says, never promoted above Not verified.
            place["web_answer"] = {"headline": "Usually busy at this hour",
                                   "summary": "Popular-times data says weekday evenings are the busiest. Nobody checked today.",
                                   "source_name": "Synthetic web summary", "retrieved_at": stamp(now - timedelta(minutes=2)),
                                   "truth_label": "not_verified", "verified": False}
        return {"ask_id": ask_id, "ask_type": "place_question", "request": None, "place_question": place,
                "clarification": None, "created_at": place["created_at"]}

    def live_check(self, status="asking", code=200):
        return self.respond({"check_id": "chk_fixture", "place_id": "plc_demo", "topic": "busy",
            "status": status, "progress": {"notified": 2, "opened": 1, "answered": 0},
            "expires_at": stamp(datetime.now(timezone.utc) + timedelta(minutes=5)), "result": None}, code)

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
            Handler.safety[self.caller(), self.path] = body
            return self.respond(body)
        if self.path != "/scout-fixture/v1/scout/preferences":
            return self.respond({}, 404)
        if body == {"enabled": False}:
            Handler.scout_until.pop(self.caller(), None)
            Handler.scout_tasks.pop(self.caller(), None)
        elif set(body) == {"enabled", "initials", "latitude", "longitude"} and body["enabled"]:
            Handler.scout_until[self.caller()] = stamp(datetime.now(timezone.utc) + timedelta(minutes=10))
            Handler.scout_tasks[self.caller()] = [{"task_id": "tsk_demo", "topic": "parking",
                "place_id": "plc_demo", "place_name": "Market Square",
                "expires_at": stamp(datetime.now(timezone.utc) + timedelta(minutes=5))}]
        else:
            return self.respond({}, 400)
        return self.respond({"enabled": body["enabled"]})

    def do_POST(self):
        body = json.loads(self.rfile.read(int(self.headers.get("Content-Length", "0"))) or b"{}")
        path = urlparse(self.path).path.removeprefix("/scout-fixture").removeprefix("/closed-fixture")
        if path == "/v1/reports":
            if not self.headers.get("Idempotency-Key") or not body.get("reference_id") or body.get("subject") != "interaction":
                return self.respond({}, 400)
            return self.respond(fixture("account.Report", "success"), 201)
        if path == "/v1/ratings/rat_demo/disputes":
            if not self.headers.get("Idempotency-Key") or not body.get("reason"):
                return self.respond({}, 400)
            Handler.disputed.add(self.caller())
            return self.respond({"case_id": "case_demo", "status": "received"})
        if path == "/v1/scout/tasks/tsk_demo/answer":
            if body != {"topic": "parking", "option": "easy"} or not self.headers.get("Idempotency-Key"):
                return self.respond({}, 400)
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
                "consent": {"current_version": "2026-09-01", "accepted_version": "2026-09-01", "accepted_at": stamp(now)}}, 201)
        if path == "/v1/asks":
            text = body["text"]
            mode = text.lower()
            if "restricted" in mode:
                return self.respond(fixture("asks.create", "restricted-intent"), 422)
            ask_id = f"ask_ui-{Handler.next_id()}"
            if "clarify" in mode:
                result = fixture("asks.create", "clarification")
                result["ask_id"] = ask_id
                Handler.asks[ask_id] = {"text": text, "result": result, "polls": 0}
                return self.respond(result, 201)
            if mode == "is parking easy at market square right now?":
                result = self.place_ask(ask_id, text, "unknown")
                result["place_question"].update(place_name="Market Square", web_answer=None,
                    progress={"notified": 0, "opened": 0, "answered": 0},
                    live_context={"topic": "parking", "places": [
                        {"place_id": "plc_north", "name": "Market Square · North"},
                        {"place_id": "plc_south", "name": "Market Square · South"}]})
                Handler.asks[ask_id] = {"text": text, "result": result, "polls": 0}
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
                Handler.asks[ask_id] = {"text": text, "result": result, "polls": 0}
                return self.respond(result, 201)
            if "line" in mode or "busy" in mode:
                result = self.place_ask(ask_id, text, "asking")
                Handler.asks[ask_id] = {"text": text, "result": result, "polls": 0}
                return self.respond(result, 201)
            result = self.service_ask(ask_id, self.new_request(text, "submitted"))
            Handler.asks[ask_id] = {"text": text, "result": result, "polls": 0}
            return self.respond(result, 201)
        if path.startswith("/v1/asks/") and path.endswith("/clarifications"):
            ask_id = path.split("/")[3]
            record = Handler.asks[ask_id]
            result = self.service_ask(ask_id, self.new_request(record["text"], "submitted"))
            record["result"] = result
            return self.respond(result)
        if path == "/v1/providers/skills/propose":
            if "inbox" in body.get("description", "").lower():
                Handler.inbox_modes[self.caller()] = True
                if "states" in body.get("description", "").lower():
                    Handler.inbox_faults[self.caller()] = ["slow", "rate", "error"]
            if body.get("description") == "Wig install":
                return self.respond({"error": {"code": "temporarily_unavailable", "message": "Suggestions unavailable", "request_id": "req_ios-fixture"}}, 503)
            return self.respond(fixture("providers.propose", "success"))
        if path == "/v1/providers/skills":
            profile = fixture("providers.skills", "success")
            known = {skill["tag"]: skill for skill in fixture("providers.propose", "success")["skills"]}
            profile.update(skills=[known.get(tag, {"tag": tag, "display": tag.replace("_", " ").capitalize(),
                                                   "requires_licence": False}) for tag in body["skill_tags"]],
                           travel_radius_m=body["travel_radius_m"], availability=body["availability"],
                           accepting=body.get("accepting", True),
                           custom_skills=[label[:1].upper() + label[1:] for label in body.get("custom_skills") or []])
            profile["business"] = body.get("business", {})
            Handler.providers[self.caller()] = profile
            return self.respond(profile)
        if path.startswith("/v1/providers/me/inbox/"):
            if self.caller() not in Handler.providers:
                return self.respond(fixture("providers.inbox", "not-a-provider"), 404)
            item = self.inbox_item(path.split("/")[5])
            if item is None:
                return self.respond(fixture("providers.decline", "not-found"), 404)
            now = stamp(datetime.now(timezone.utc))
            if path.endswith("/decline"):
                if item["status"] not in ("open", "declined"):
                    return self.respond(fixture("providers.decline", "request-closed"), 409)
                item["status"] = "declined"
                return self.respond(item)
            if path.endswith("/reservation"):
                if item["status"] != "selected":
                    return self.respond(fixture("providers.reservation", "no-reservation"), 409)
                if body["decision"] == "confirm":
                    item["status"] = "confirmed"
                    item["reservation"].update(status="confirmed", confirmed_at=now)
                else:
                    item["status"] = "not_chosen"
                    item["reservation"].update(status="released", ended_at=now)
                return self.respond(item)
        identifier = path.split("/")[3]
        if path.endswith("/offers"):
            return self.send_offer(identifier, body)
        record = self.requests[identifier]
        if path.endswith("/rating"):
            if record["request"]["status"] != "completed" or "rating" in record:
                return self.respond(fixture("requests.select", "not-selectable"), 409)
            record["rating"] = {"rating_id": "rat_demo", "status": "submitted"}
            return self.respond(record["rating"])
        if path.endswith("/select"):
            if record["request"]["status"] == "user_selected":
                return self.respond(fixture("requests.select", "already-selected"), 409)
            if record["request"]["status"] != "ranked":
                return self.respond(fixture("requests.select", "not-selectable"), 409)
            record.update(chosen=body["offer_id"], booking_polls=0)
            result = shifted(fixture("requests.select", "success"), record["delta"])
            result.update(request_id=identifier, text=record["request"]["text"])
            result["reservation"]["offer_id"] = body["offer_id"]
            record["request"] = result
            return self.respond(result)
        if path.endswith("/cancel"):
            result = fixture("requests.get", "canceled")
            result.update(request_id=identifier, text=record["request"]["text"])
            reservation = record["request"].get("reservation")
            if reservation and reservation["status"] == "pending":
                result["reservation"] = dict(reservation, status="canceled", ended_at=stamp(datetime.now(timezone.utc)))
            record["request"] = result
            return self.respond(result)
        self.respond({}, 404)

    def do_GET(self):
        path = urlparse(self.path).path.removeprefix("/scout-fixture").removeprefix("/closed-fixture")
        if (self.caller(), path) in Handler.safety:
            return self.respond(Handler.safety[self.caller(), path])
        if path.startswith("/v1/me/blocks/"):
            return self.respond({"blocked": False, "revision": 1})
        if path == "/v1/me/notifications":
            return self.respond(fixture("account.Preferences", "success"))
        if path == "/v1/me/privacy":
            return self.respond(fixture("account.Privacy", "success"))
        if path == "/v1/scout/preferences":
            return self.respond({"available_until": Handler.scout_until.get(self.caller())})
        if path == "/v1/scout/tasks":
            return self.respond({"tasks": Handler.scout_tasks.get(self.caller(), [])})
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
        if path == "/v1/me":
            return self.respond({
                "account": self.fixture_account(),
                "consent": {"current_version": "2026-09-01", "accepted_version": "2026-09-01",
                            "accepted_at": stamp(datetime.now(timezone.utc))}})
        if path == "/health":
            return self.respond({"status": "UP", "version": "synthetic-ui-fixtures"})
        if path == "/v1/me/reputation/v2":
            score = {"state": "scored", "value": 95 if self.caller() in Handler.disputed else 85, "completed_jobs": 25}
            return self.respond({"version": "v2", "overall": score, "skills": {"braids": score},
                                 "verified": True, "updated_at": "2026-12-12T10:00:00Z"})
        if path == "/v1/providers/me/ratings":
            held = self.caller() in Handler.disputed
            query = parse_qs(urlparse(self.path).query)
            reviews = [{"rating_id": "rat_demo", "submitted_at": "2026-12-12T10:00:00Z", "score": 55,
                        "review": None if held else "I booked a different service.",
                        "can_dispute": not held, "status": "held" if held else "published"}]
            for n in range(1, 11):
                reviews.append({"rating_id": f"rat_old{n}", "submitted_at": f"2026-12-{12-n:02}T10:00:00Z",
                                "score": 90, "review": f"Earlier booking {n}", "status": "published", "can_dispute": False})
            if query.get("cursor") == ["rat_old9"]:
                return self.respond(reviews[10:])
            return self.respond(reviews[:int(query.get("limit", ["50"])[0])])
        if path == "/v1/providers/me":
            profile = Handler.providers.get(self.caller())
            if profile is None:
                return self.respond(fixture("providers.me", "not-a-provider"), 404)
            return self.respond(profile)
        if path == "/v1/providers/me/inbox":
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
            return self.respond({"items": self.inbox(), "notifications_per_hour": 4})
        if path.startswith("/v1/asks/"):
            ask_id = path.split("/")[3]
            record = Handler.asks[ask_id]
            record["polls"] += 1
            result = record["result"]
            if result.get("place_question") and result["place_question"]["status"] == "asking" and record["polls"] > 1:
                record["result"] = result = self.place_ask(ask_id, record["text"], "unknown")
            return self.respond(result)
        identifier = path.split("/")[3]
        record = self.requests[identifier]
        if path.endswith("/rating"):
            if "rating" not in record:
                return self.respond(fixture("providers.decline", "not-found"), 404)
            return self.respond(record["rating"])
        if path.endswith("/offers"):
            if "book" in record["mode"]:
                result = shifted(fixture("requests.offers", "sms-and-app"), record["delta"])
                if record["request"].get("reservation", {}).get("status") in ("released", "timed_out"):
                    result["offers"] = [offer for offer in result["offers"] if offer["offer_id"] != record["chosen"]]
                result["request_id"] = identifier
                return self.respond(result)
            result = fixture("requests.offers", "business-profile" if "business" in record["mode"] else "success")
            if "sorting" in record["mode"]:
                result["offers"].reverse()
            result["request_id"] = identifier
            return self.respond(result)
        if record["request"]["status"] in ("draft", "canceled", "expired"):
            return self.respond(record["request"])
        if record.get("chosen"):
            if record["request"]["status"] == "user_selected":
                record["request"] = self.booking_state(identifier, record)
            return self.respond(record["request"])
        record["polls"] += 1
        mode = record["mode"]
        if "cached" in mode and record["polls"] > 1:
            return self.respond(fixture("requests.get", "transient-error"), 500)
        if "progress" in mode or record["polls"] < 2:
            state = "awaiting-responses"
        elif "empty" in mode:
            state = "empty"
        else:
            state = "success"
        if "cached" in mode:
            state = "success"
        result = fixture("requests.get", state)
        if "book" in mode:
            result = shifted(result, record["delta"])
        result.update(request_id=identifier, text=record["request"]["text"])
        record["request"] = result
        self.respond(result)


if __name__ == "__main__":
    ThreadingHTTPServer(("127.0.0.1", int(sys.argv[1]) if len(sys.argv) > 1 else 18084), Handler).serve_forever()

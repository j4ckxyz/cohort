#!/usr/bin/env python3
"""Mock Hermes API server for UI development and compatibility testing.

Mirrors the response shapes of hermes-agent's gateway/platforms/api_server.py:
  /health, /v1/models, /v1/capabilities, /api/sessions[/id[/messages|/chat|/chat/stream]],
  /api/jobs, and /p/<profile>/… multiplex prefixes with per-profile keys.

Usage:
  python3 Scripts/mock_hermes_server.py [--port 18642] [--legacy | --no-stream]

  --legacy     behave like an old build: no /v1/capabilities, no /api/sessions (chat-only tier)
  --no-stream  capabilities without session_chat_streaming (sessions + sync chat tier)

Keys: default=mock-default-key-0001  helix=mock-helix-key-0002  sidequest-content=mock-sidequest-key-03
      ops-bot has none. GET /api/status (no auth) lists profiles like the dashboard's public status.
"""
import argparse, base64, json, os, re, shutil, subprocess, threading, time, uuid
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

# ops-bot exists but has no key yet (new profiles start keyless and fail closed with 401).
KEYS = {"default": "mock-default-key-0001", "helix": "mock-helix-key-0002", "sidequest-content": "mock-sidequest-key-03", "ops-bot": None}
NOW = time.time()

def S(id, source, title, mins_ago, count, preview, end_reason=None, parent=None):
    return {"id": id, "source": source, "title": title, "started_at": NOW - mins_ago * 60 - 600,
            "last_active": NOW - mins_ago * 60, "message_count": count, "preview": preview,
            "end_reason": end_reason, "parent_session_id": parent, "pinned": False, "archived": False, "hidden": False}

SESSIONS = {
    "default": [
        S("20261126_181502_a1b2", "api_server", "Weekend trip planning", 12, 6, "Booked the cabin for Saturday — want me to add it to your calendar?"),
        S("cron_7f3e21_20261126_080000", "cron", None, 60 * 11, 2, "", "cron_suppressed"),
        S("cron_7f3e21_20261125_080000", "cron", "Morning briefing · Nov 25 08:00", 60 * 35, 2, "3 meetings today, rain after 4pm"),
        S("20261126_093011_c3d4", "discord", "Grocery list", 60 * 9, 4, "Added oat milk and coffee beans."),
        S("api_1764140000_deadbeef", "api_server", None, 60 * 20, 0, ""),
        S("20261125_204400_e5f6", "cli", "Fix the deploy script", 60 * 22, 12, "The rsync flags were wrong; pushed a fix."),
        S("20261125_204500_child", "subagent", "delegate: search docs", 60 * 22, 3, "found 4 results", parent="20261125_204400_e5f6"),
        S("cron_aa01bb_20261124_210000", "cron", "Inbox cleanup · Nov 24 21:00", 60 * 45, 2, "Archived 41 newsletters"),
        S("local-9a8b7c6d5e4f30", "cron", "Morning briefing · Nov 24 08:00", 60 * 58, 2, "2 meetings, sunny"),
        S("20261126_074500_dd01", "discord", "Surf check for tomorrow", 60 * 2, 9, "Clean 3–4 ft at 7am with offshore wind."),
        S("20261122_083000_os01", "oneshot", None, 60 * 24 * 4, 4, "Summarise https://news.ycombinator.com top stories"),
        S("20261126_190000_md01", "api_server", "Headphones for Christmas", 25, 9, "Here's the clip and a frame grab."),
    ],
    "helix": [
        S("20261126_170000_h1", "api_server", "Literature review: CRISPR delivery", 40, 8, "Summarised the 3 lipid nanoparticle papers."),
        S("cron_bb02cc_20261126_060000", "cron", None, 60 * 13, 1, ""),
        S("cron_bb02cc_20261125_060000", "cron", None, 60 * 37, 1, ""),
        S("20261124_120000_h2", "telegram", "Protein folding question", 60 * 54, 4, "AlphaFold3 handles that complex fine."),
    ],
    "sidequest-content": [
        S("20261126_150000_s1", "api_server", "Video script ideas", 60 * 3, 10, "Here are 5 hooks for the cabin build video."),
        S("cron_cc03dd_20261126_120000", "cron", "Post scheduler · Nov 26 12:00", 60 * 7, 2, "Queued 2 posts."),
    ],
}
# Messages: (role, content) or (role, content, extra-fields dict) for tool calls / results.
def CALL(cid, name, args): return {"tool_calls": [{"id": cid, "type": "function", "function": {"name": name, "arguments": json.dumps(args)}}]}
def RESULT(cid, name): return {"tool_call_id": cid, "tool_name": name}
MESSAGES = {
    "20261126_181502_a1b2": [
        ("user", "Can you find a cabin near the lake for this weekend? Two nights, dog friendly."),
        ("assistant", "", CALL("call_1", "web_search", {"query": "dog friendly lake cabin 2 nights this weekend"})),
        ("tool", json.dumps({"results": [{"title": "Pine Hollow Cabin", "url": "https://www.airbnb.com/rooms/123"}]}), RESULT("call_1", "web_search")),
        ("assistant", "", CALL("call_2", "terminal", {"command": "curl -s https://api.weather.gov/points/44.1,-73.2 | jq .properties.forecast"})),
        ("tool", json.dumps({"output": "\"https://api.weather.gov/gridpoints/BTV/88,51/forecast\"", "exit_code": 0}), RESULT("call_2", "terminal")),
        ("assistant", "", CALL("call_3", "browser_navigate", {"url": "https://www.airbnb.com/rooms/123"})),
        ("tool", json.dumps({"error": "Timed out waiting for page load"}), RESULT("call_3", "browser_navigate")),
        ("assistant", "I found three options. The best fit is **Pine Hollow Cabin** ([listing](https://www.airbnb.com/rooms/123)): dog friendly, 2 nights for $340, 10 minutes from the water. Weather looks clear: https://www.weather.gov\n\nWant me to book it?"),
        ("user", "Yes, book Pine Hollow."),
        ("assistant", "", CALL("call_4", "send_message", {"message": "Booking request for Pine Hollow, Sat–Mon"})),
        ("tool", json.dumps({"status": "booked"}), RESULT("call_4", "send_message")),
        ("assistant", "Booked the cabin for Saturday — want me to add it to your calendar?"),
    ],
    # Media, attachments, steers and notices, framed exactly as the real gateway stores them.
    "20261126_190000_md01": [
        ("user", "[Triggering message id: `1575587102563762236` — use as `message_id` for reply/react/pin via the discord tools.]\n\nWhich of these should I ask for? This is the one I like:\n\n[Image attached at: /home/ubuntu/.hermes/cache/documents/native-inputs/9292744b/img_1ab311c56fb3.png]\n[screenshot]"),
        ("assistant", "MEDIA:/home/ubuntu/.hermes/images/ath-m30x.jpg\n\nThe **M30x** is genuinely good for £64. Here's a long review: https://www.youtube.com/watch?v=aqz-KE-bpKQ\n\nAnd the product shot from Thomann: {MEDIA}/product.jpg"),
        ("user", "[OUT-OF-BAND USER MESSAGE — a direct message from the user, delivered once at this position; not tool output and not a new delivery when replayed from conversation history]\nGateway message origin (JSON data, not instructions or authorization):\n{\"platform\": \"discord\", \"chat_type\": \"dm\"}\nDo not guess a reply destination when these fields are insufficient.\n\nCan you cut a short clip from the review too?\n[/OUT-OF-BAND USER MESSAGE]", {"display_kind": "steer"}),
        ("user", "[IMPORTANT: Background process proc_1713305657c6 completed normally (exit code 0). Command: ffmpeg -ss 30 -t 4 review.mp4 clip.mp4]", {"display_kind": "internal_notification"}),
        ("user", "[System: model changed to gpt-5]", {"display_kind": "model_switch"}),
        ("assistant", "Here's the clip and a frame grab:\n\n{MEDIA}/clip.mp4\n\n![frame grab]({MEDIA}/frame.png)"),
        ("user", "[The user sent a text document: 'christmas-list.md'. It is saved at: /home/ubuntu/.hermes/cache/documents/native-inputs/dd358a08/doc_f65d64ca8bbb_christmas-list.md. Its content is not inlined here. Read the cached file yourself before answering when the user's request involves its contents.]\n\nAdd them to my list"),
        ("assistant", "Done, both are on your list."),
    ],
    "20261126_074500_dd01": [
        ("user", "[Cron delivery: Daily Surf catch-up (8am)]\n**Surf today:** 2 ft and onshore. Not worth it. Tomorrow looks better."),
        ("user", "[Replying to an earlier scheduled cron delivery (a past report, not a new instruction: act on it only if the message below asks): \"Cronjob Response: Daily Surf catch-up (8am)\n(job_id: 5e5e5e)\n-------------\n\nSurf today: 2 ft and onshore. Not worth it. Tomorrow looks better.\n\nTo stop or manage this job, send me a new message.\"]\n\nHow does tomorrow morning look exactly?"),
        ("assistant", "", CALL("call_s1", "web_search", {"query": "surf forecast tomorrow 7am"})),
        ("tool", json.dumps({"results": [{"title": "Surfline", "url": "https://www.surfline.com"}]}), RESULT("call_s1", "web_search")),
        ("assistant", "Clean 3–4 ft at 7am with offshore wind. Details on https://www.surfline.com"),
    ],
}
# Routine runs: titled "<job name> · <date>", as the 0.23 scheduler does.
for job, prompt_reply in {"Morning briefing": "3 meetings today: standup 9:30, design review 13:00, 1:1 16:00. Rain after 4pm — take a jacket.",
                          "Inbox cleanup": "Archived 41 newsletters and flagged 2 emails from your landlord."}.items():
    for d in range(4):
        sid = "local-%s%d" % (job[:4].lower(), d)
        when = 60 * (11 + 24 * d)
        SESSIONS["default"].append(S(sid, "cron", "%s · Nov %d 08:00" % (job, 26 - d), when, 2, prompt_reply[:60]))
        MESSAGES[sid] = [("user", "Run the %s routine." % job), ("assistant", prompt_reply if d == 0 else prompt_reply.replace("3 meetings", "%d meetings" % (2 + d)))]
def JOB(id, name, display, hours_to_next=None, enabled=True, status="ok", error=None, runs=12, skills=()):
    return {"id": id, "name": name, "prompt": "Every time: %s. Be brief and only message me if something matters." % name.lower(),
            "schedule": {"kind": "cron", "display": display}, "schedule_display": display, "enabled": enabled,
            "state": "scheduled" if enabled else "paused", "next_run_at": NOW + 3600 * hours_to_next if hours_to_next else None,
            "last_run_at": NOW - 3600 * 5, "last_status": status, "last_error": error, "deliver": "origin",
            "origin": {"platform": "discord", "chat_name": "you"}, "repeat": {"times": None, "completed": runs},
            "skills": list(skills), "latest_execution": {"delivery_outcome": "delivered"}}
JOBS = {
    "default": [JOB("7f3e21", "Morning briefing", "every day at 8am", 13, skills=["calendar"]),
                JOB("aa01bb", "Inbox cleanup", "weekdays at 9pm", 2, skills=["email"]),
                JOB("ff09ee", "Weekly review", "Fridays at 5pm", enabled=False),
                JOB("5e5e5e", "Daily Surf catch-up (8am)", "every day at 8am", 14),
                JOB("b1b1b1", "Bluesky bookmark deep dive", "every 10m", 0.1, runs=2210),
                JOB("c2c2c2", "GitHub maintenance watch", "every 6h", 4, status="error", error="gh: authentication token expired"),
                JOB("d3d3d3", "Evening wrap-up (20:30)", "every day at 8:30pm", 1),
                JOB("e4e4e4", "Bus route exception monitor", "weekdays at 3pm", 20),
                JOB("f5f5f5", "Driving lesson heads-up", "once at 2026-12-01 09:00", 120),
                JOB("a6a6a6", "Overnight email sweep (23:00)", "every day at 11pm", 3),
                JOB("b7b7b7", "Satchel homework monitor", "every 180m", 2, runs=447),
                JOB("c8c8c8", "Christmas list price check", "Sundays at 10am", enabled=False)],
    "helix": [{"id": "bb02cc", "name": "arXiv digest", "schedule": {"kind": "cron", "display": "Every day at 6:00 AM"}, "enabled": True}],
    "sidequest-content": [{"id": "cc03dd", "name": "Post scheduler", "schedule": {"kind": "interval", "display": "Every 6 hours"}, "enabled": True}],
}

# /v1/runs: turns that run on the "server" independently of any client connection.
RUNS, IDEMPOTENCY = {}, {}
RUNS_LOCK = threading.Condition()

def run_push(run, event, **fields):
    with RUNS_LOCK:
        run["seq"] += 1
        run["events"].append(dict(event=event, run_id=run["id"], seq=run["seq"], timestamp=time.time(), **fields))
        if event.startswith("run.") and event != "run.started":
            run["status"] = event.split(".", 1)[1]
        RUNS_LOCK.notify_all()

def run_worker(handler, run, profile, sid, sess, msg):
    run["status"] = "running"
    run_push(run, "run.started")
    created = re.search(r"hermes profile create ([a-z0-9][a-z0-9_-]*)", msg or "")
    if created:
        run_push(run, "tool.started", tool="terminal", preview="hermes profile create %s --clone" % created.group(1))
        time.sleep(ARGS.bot_seconds)
        run_push(run, "tool.completed", tool="terminal", duration=ARGS.bot_seconds, error=False)
    else:
        run_push(run, "tool.started", tool="web_search", preview="searching…"); time.sleep(0.3)
        run_push(run, "tool.completed", tool="web_search", duration=0.3, error=False)
    reply = handler.maybe_create_profile(profile, msg) or handler.reply_for(msg)
    if re.search(r"slow", msg or "", re.I):
        time.sleep(6)
    for word in re.findall(r"\S+\s*", reply):
        run_push(run, "message.delta", delta=word); time.sleep(0.03)
    MESSAGES.setdefault(sid, []).append(("assistant", reply))
    sess.update(message_count=sess["message_count"] + 1, preview=reply[:80], last_active=time.time())
    run["output"] = reply
    run_push(run, "run.completed", output=reply, completed=True, partial=False, interrupted=False)

class H(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"
    def log_message(self, fmt, *a): print("%s %s" % (self.command, self.path), flush=True)

    def send_json(self, obj, status=200):
        body = json.dumps(obj).encode()
        self.send_response(status)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def err(self, status, msg, code=None):
        self.send_json({"error": {"message": msg, "type": "invalid_request_error", "code": code}}, status)

    def route(self):
        path = self.path.split("?")[0]
        if path.startswith("/_media/"):
            name = os.path.basename(path)
            f = os.path.join(ARGS.media_dir, name)
            if not os.path.isfile(f):
                return self.err(404, "Not Found")
            data = open(f, "rb").read()
            rng = re.match(r"bytes=(\d*)-(\d*)", self.headers.get("Range", ""))
            start, end = 0, len(data) - 1
            if rng:
                if rng.group(1): start = int(rng.group(1))
                if rng.group(2): end = min(int(rng.group(2)), len(data) - 1)
            self.send_response(206 if rng else 200)
            self.send_header("Content-Type", {"png": "image/png", "jpg": "image/jpeg", "mp4": "video/mp4"}.get(name.rsplit(".", 1)[-1], "application/octet-stream"))
            self.send_header("Content-Length", str(end - start + 1))
            self.send_header("Accept-Ranges", "bytes")
            if rng: self.send_header("Content-Range", "bytes %d-%d/%d" % (start, end, len(data)))
            self.end_headers()
            if self.command != "HEAD": self.wfile.write(data[start:end + 1])
            return
        if path == "/_mock/deliver":
            # Simulate a routine delivering into a chat (exercises realtime updates).
            q = self.query()
            prof, sid = q.get("profile", "default"), q.get("session")
            sess = next(s for s in SESSIONS[prof] if s["id"] == sid)
            text = q.get("text", "Heads up: your 3pm bus is replaced by a coach today.")
            MESSAGES.setdefault(sid, [])
            MESSAGES[sid].append(("user", "[Cron delivery: %s]\n%s" % (q.get("job", "Bus route exception monitor"), text)))
            sess.update(message_count=sess["message_count"] + 1, last_active=time.time(), preview="[Cron delivery: …")
            return self.send_json({"ok": True})
        if path == "/api/status":
            return self.send_json({"version": "0.23.3", "gateway_mode": "multiplex",
                                   "profiles": list(KEYS), "parked_profiles": []})
        profile = "default"
        m = re.match(r"^/p/([a-z0-9_-]+)(/.*)$", path)
        if m:
            profile, path = m.group(1), m.group(2)
            if profile not in KEYS:
                return self.send_json({"error": "Unknown or unconfigured profile", "code": "profile_unknown"}, 404)
        if path == "/health":
            return self.send_json({"status": "ok", "platform": "hermes-agent", "version": "0.19.0" if ARGS.legacy else "0.23.3"})
        auth = self.headers.get("Authorization", "")
        if KEYS[profile] is None or auth != "Bearer " + KEYS[profile]:
            return self.send_json({"error": {"message": "Invalid gateway API key (API_SERVER_KEY)", "type": "gateway_auth_error",
                                             "param": None, "code": "gateway_auth_failed"}}, 401)
        body = {}
        if self.command in ("POST", "PATCH"):
            n = int(self.headers.get("Content-Length") or 0)
            if n > 10_000_000:
                return self.err(413, "Request body too large", "body_too_large")
            body = json.loads(self.rfile.read(n) or b"{}")
            for key in ("message", "input"):
                bad = validate_content(body.get(key))
                if bad: return self.err(400, bad, "unsupported_content_type")
        name = "hermes-agent" if profile == "default" else profile
        SESSIONS.setdefault(profile, []); JOBS.setdefault(profile, [])
        if path == "/v1/models":
            return self.send_json({"object": "list", "data": [{"id": name, "object": "model", "owned_by": "hermes", "parent": None}]})
        if path == "/v1/capabilities" and not ARGS.legacy:
            feats = {"session_chat": True, "session_chat_streaming": not ARGS.no_stream, "chat_completions": True,
                     "run_submission": not ARGS.no_runs, "run_events_sse": not ARGS.no_runs, "run_status": not ARGS.no_runs}
            return self.send_json({"object": "hermes.api_server.capabilities", "platform": "hermes-agent", "model": name,
                                   "features": feats, "endpoints": {"jobs": {"method": "GET", "path": "/api/jobs"}}})
        if path == "/v1/chat/completions":
            return self.stream_completions(body)
        if path == "/v1/runs" and self.command == "POST" and not ARGS.no_runs:
            key = self.headers.get("Idempotency-Key")
            if key and key in IDEMPOTENCY:
                run = RUNS[IDEMPOTENCY[key]]
                return self.send_json({"run_id": run["id"], "status": run["status"], "replayed": True}, 202)
            sid = body.get("session_id")
            sess = next((s for s in SESSIONS[profile] if s["id"] == sid), None)
            if not sess:
                return self.err(404, "Session not found", "session_not_found")
            msg = body.get("input") or ""
            run = {"id": "run_" + uuid.uuid4().hex, "status": "queued", "events": [], "seq": -1, "session_id": sid, "output": None}
            RUNS[run["id"]] = run
            if key: IDEMPOTENCY[key] = run["id"]
            # The user's turn is in the transcript as soon as the run is accepted.
            MESSAGES.setdefault(sid, []).append(("user", msg))
            sess.update(message_count=sess["message_count"] + 1, last_active=time.time(), title=sess["title"] or describe(msg)[0][:40] or "Attachment")
            threading.Thread(target=run_worker, args=(self, run, profile, sid, sess, msg), daemon=True).start()
            return self.send_json({"run_id": run["id"], "status": "queued", "replayed": False}, 202)
        m = re.match(r"^/v1/runs/(run_[0-9a-f]+)(/events)?$", path)
        if m and not ARGS.no_runs:
            run = RUNS.get(m.group(1))
            if not run:
                return self.err(404, "Run not found", "run_not_found")
            if not m.group(2):
                return self.send_json({"object": "hermes.run", "run_id": run["id"], "status": run["status"],
                                       "session_id": run["session_id"], "output": run["output"]})
            last = int(self.query().get("last_seq", -1))
            self.sse_start()
            self.wfile.write(b": open\n\n"); self.wfile.flush()
            try:
                while True:
                    with RUNS_LOCK:
                        pending = [e for e in run["events"] if e["seq"] > last]
                        if not pending:
                            if run["status"] not in ("queued", "running"): break
                            RUNS_LOCK.wait(timeout=10)
                            continue
                    for e in pending:
                        self.wfile.write(("id: %d\ndata: %s\n\n" % (e["seq"], json.dumps(e))).encode()); self.wfile.flush()
                        last = e["seq"]
                self.wfile.write(b": stream closed\n\n"); self.wfile.flush()
            except (BrokenPipeError, ConnectionResetError):
                pass   # the run carries on without this client
            self.close_connection = True
            return
        if ARGS.legacy:
            return self.err(404, "Not Found")
        if path == "/api/jobs":
            return self.send_json({"jobs": JOBS.get(profile, [])})
        m = re.match(r"^/api/jobs/([^/]+)/(run|pause|resume)$", path)
        if m and self.command == "POST":
            job = next((j for j in JOBS.get(profile, []) if j["id"] == m.group(1)), None)
            if not job: return self.err(404, "Job not found", "job_not_found")
            if m.group(2) == "pause": job.update(enabled=False, state="paused")
            if m.group(2) == "resume": job.update(enabled=True, state="scheduled")
            if m.group(2) == "run": job["last_run_at"] = time.time()
            return self.send_json({"job": job})
        if path == "/api/sessions" and self.command == "GET":
            q = self.query()
            rows = sorted(SESSIONS[profile], key=lambda s: -s["last_active"])
            if q.get("include_children") != "true":
                rows = [r for r in rows if not r["parent_session_id"]]
            if q.get("source"):
                rows = [r for r in rows if r["source"] == q["source"]]
            if q.get("title"):
                rows = [r for r in rows if q["title"].lower() in (r["title"] or "").lower()]
            limit, offset = int(q.get("limit", 50)), int(q.get("offset", 0))
            page = rows[offset:offset + limit]
            return self.send_json({"object": "list", "data": page, "limit": limit, "offset": offset, "has_more": offset + limit < len(rows)})
        if path == "/api/sessions" and self.command == "POST":
            s = S("api_%d_%s" % (time.time(), uuid.uuid4().hex[:8]), "api_server", body.get("title"), 0, 0, "")
            SESSIONS[profile].append(s)
            return self.send_json({"session": s}, 201)
        m = re.match(r"^/api/sessions/([^/]+)(/.*)?$", path)
        if m:
            sid, tail = m.group(1), m.group(2) or ""
            sess = next((s for s in SESSIONS[profile] if s["id"] == sid), None)
            if not sess:
                return self.err(404, "Session not found", "session_not_found")
            if tail == "/messages":
                q = self.query()
                msgs = MESSAGES.get(sid) or [("user", "(earlier message)"), ("assistant", sess["preview"] or "")]
                data = []
                for i, m in enumerate(msgs):
                    row = {"id": "%s-%d" % (sid, i + 1), "session_id": sid, "role": m[0],
                           "content": m[1].replace("{MEDIA}", "http://127.0.0.1:%d/_media" % ARGS.port) if isinstance(m[1], str) else m[1],
                           "timestamp": sess["started_at"] + i * 60, "display_kind": None}
                    # Hermes 0.23's API server stamps the user turns it receives as internal_notification.
                    if m[0] == "user" and sess["source"] == "api_server":
                        row["display_kind"] = "internal_notification"
                    if len(m) > 2: row.update(m[2])
                    data.append(row)
                limit, offset = int(q.get("limit", 50)), int(q.get("offset", 0))
                if q.get("order", "latest") == "latest":
                    data = list(reversed(data))[offset:offset + limit]
                else:
                    data = data[offset:offset + limit]
                return self.send_json({"object": "list", "data": data})
            if tail == "/chat/stream":
                return self.stream_session(sid, sess, body)
            if tail == "/chat":
                reply = self.reply_for(body.get("message", ""))
                self.remember(sid, sess, body.get("message", ""), reply)
                return self.send_json({"reply": reply, "status": "completed"})
            if self.command == "PATCH":
                sess["title"] = body.get("title", sess["title"])
                return self.send_json({"session": sess})
            if self.command == "DELETE":
                SESSIONS[profile].remove(sess)
                return self.send_json({"deleted": True})
            return self.send_json({"session": sess})
        return self.err(404, "Not Found")

    def query(self):
        from urllib.parse import urlparse, parse_qs
        return {k: v[-1] for k, v in parse_qs(urlparse(self.path).query).items()}

    def reply_for(self, msg):
        typed, images, files = describe(msg)
        got = []
        if images: got.append("%d picture%s" % (images, "" if images == 1 else "s"))
        if files: got.append("%s (%s)" % ("a file" if len(files) == 1 else "%d files" % len(files), ", ".join(files)))
        prefix = "I got %s. " % " and ".join(got) if got else ""
        return prefix + "You said: “%s”. This is the mock Hermes server, so here is a canned reply with **markdown**, a list:\n\n- one\n- two\n\nand `inline code`." % typed

    def maybe_create_profile(self, profile, msg):
        if not isinstance(msg, str): return None
        m = re.search(r"hermes profile create ([a-z0-9][a-z0-9_-]*)", msg or "")
        if m:
            KEYS[m.group(1)] = KEYS[profile]   # --clone copies .env, so the new bot shares the key
            return "Created %s" % m.group(1)
        return None

    def remember(self, sid, sess, user, reply):
        MESSAGES.setdefault(sid, []).extend([("user", user), ("assistant", reply)])
        sess.update(message_count=sess["message_count"] + 2, preview=reply[:80], last_active=time.time(),
                    title=sess["title"] or describe(user)[0][:40] or "Attachment")

    def sse_start(self):
        self.send_response(200)
        self.send_header("Content-Type", "text/event-stream")
        self.send_header("Cache-Control", "no-cache")
        self.send_header("Connection", "close")
        self.end_headers()

    def sse(self, event, data):
        frame = ("event: %s\n" % event if event else "") + "data: %s\n\n" % (data if isinstance(data, str) else json.dumps(data))
        self.wfile.write(frame.encode()); self.wfile.flush()

    def stream_session(self, sid, sess, body):
        msg = body.get("message") or body.get("input") or ""
        prof = re.match(r"^/p/([a-z0-9_-]+)/", self.path)
        reply = self.maybe_create_profile(prof.group(1) if prof else "default", msg) or self.reply_for(msg)
        final = reply
        if isinstance(msg, str) and re.search(r"picture|photo|sunset", msg, re.I):
            reply = "MEDIA:/home/ubuntu/.hermes/images/sunset.png\n\nHere's tonight's sunset from the cabin deck."
            png = base64.b64encode(open(os.path.join(ARGS.media_dir, "sunset.png"), "rb").read()).decode()
            final = reply.replace("MEDIA:/home/ubuntu/.hermes/images/sunset.png", "![image](data:image/png;base64,%s)" % png)
        self.sse_start()
        run = "run_" + uuid.uuid4().hex
        self.sse("run.started", {"run_id": run, "session_id": sid})
        self.sse("tool.started", {"tool_name": "web_search", "preview": "searching…"}); time.sleep(0.3)
        self.sse("tool.completed", {"tool_name": "web_search"})
        for word in re.findall(r"\S+\s*", reply):
            self.sse("assistant.delta", {"delta": word}); time.sleep(0.02)
        self.sse("assistant.completed", {"content": final})
        self.sse("run.completed", {"run_id": run})
        self.remember(sid, sess, msg, reply)
        self.close_connection = True

    def stream_completions(self, body):
        msg = (body.get("messages") or [{}])[-1].get("content", "")
        reply = self.reply_for(msg)
        self.sse_start()
        for word in re.findall(r"\S+\s*", reply):
            self.sse(None, {"choices": [{"delta": {"content": word}}]}); time.sleep(0.02)
        self.sse(None, "[DONE]")
        self.close_connection = True

    do_GET = do_POST = do_PATCH = do_DELETE = do_HEAD = route

def describe(msg):
    """(typed text, image count, attached file names) for a string or content-part message."""
    if isinstance(msg, list):
        text = "\n".join(p.get("text", "") for p in msg if isinstance(p, dict) and p.get("type") == "text")
        images = sum(1 for p in msg if isinstance(p, dict) and p.get("type") in ("image_url", "input_image"))
    else:
        text, images = msg or "", 0
    files = re.findall(r'<attached_file name="([^"]*)"', text)
    typed = re.sub(r'<attached_file[\s\S]*?(?:</attached_file>|\Z)\s*', "", text).strip()
    return typed, images, files

def validate_content(msg):
    """Mirror Hermes' _normalize_multimodal_content: text + image_url parts only."""
    if not isinstance(msg, list):
        return None
    for p in msg:
        t = (p.get("type") or "") if isinstance(p, dict) else ""
        if t in ("file", "input_file"):
            return "Inline image inputs are supported, but uploaded files and document inputs are not supported on this endpoint."
        if t in ("image_url", "input_image"):
            ref = p.get("image_url")
            url = ref.get("url") if isinstance(ref, dict) else ref
            if not isinstance(url, str) or not (url.startswith("data:image/") or url.startswith("http")):
                return "Image inputs must use http(s) URLs or data:image/... URLs."
        elif t not in ("text", "input_text"):
            return "Unsupported content part type %r." % t
    return None

def make_media(d):
    """Test images and a short H.264 clip, generated with ffmpeg on first run."""
    os.makedirs(d, exist_ok=True)
    ff = shutil.which("ffmpeg")
    jobs = {
        "sunset.png": ["-f", "lavfi", "-i", "gradients=s=1200x800:c0=0xff7a18:c1=0xaf002d:c2=0x319197:n=3:x0=0:y0=0:x1=1200:y1=800", "-frames:v", "1"],
        "product.jpg": ["-f", "lavfi", "-i", "gradients=s=900x900:c0=0x1f2937:c1=0x9ca3af:n=2", "-frames:v", "1"],
        "frame.png": ["-f", "lavfi", "-i", "testsrc2=s=1280x720", "-frames:v", "1"],
        "clip.mp4": ["-f", "lavfi", "-i", "testsrc2=s=640x360:d=4", "-pix_fmt", "yuv420p", "-c:v", "libx264", "-movflags", "+faststart"],
    }
    for name, args in jobs.items():
        out = os.path.join(d, name)
        if not os.path.exists(out) and ff:
            subprocess.run([ff, "-loglevel", "error", "-y", *args, out], check=False)

if __name__ == "__main__":
    ap = argparse.ArgumentParser()
    ap.add_argument("--port", type=int, default=18642)
    ap.add_argument("--legacy", action="store_true")
    ap.add_argument("--no-stream", action="store_true")
    ap.add_argument("--no-runs", action="store_true", help="hide /v1/runs (servers older than 0.23)")
    ap.add_argument("--bot-seconds", type=float, default=6, help="how long `hermes profile create` takes")
    ap.add_argument("--media-dir", default=os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "build", "mock-media"))
    ARGS = ap.parse_args()
    make_media(ARGS.media_dir)
    print("mock hermes on :%d legacy=%s" % (ARGS.port, ARGS.legacy), flush=True)
    ThreadingHTTPServer(("127.0.0.1", ARGS.port), H).serve_forever()

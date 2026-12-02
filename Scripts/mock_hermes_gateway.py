#!/usr/bin/env python3
"""Mock Hermes gateway for tests: username and password sign-in, REST lists and the /api/ws socket.

Speaks both dialects Cohort meets: `--dialect standalone` (hermes dashboard / hermes serve) and
`--dialect webapp` (the gateway's own listener). Shapes follow Hermes 0.23.5. The "model" answers
"Echo: <message>"; APPROVE asks for approval, QUESTION asks a question, SLOW takes its time, and
EARLY answers the send only after the turn has begun.

  python3 Scripts/mock_hermes_gateway.py --port 0 --dialect webapp      # admin / mock-password
"""
import argparse
import base64
import hashlib
import json
import os
import re
import struct
import socketserver
import sys
import threading
import time
import uuid
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import parse_qs, unquote, urlsplit

ap = argparse.ArgumentParser()
ap.add_argument("--port", type=int, default=0)
ap.add_argument("--dialect", choices=["standalone", "webapp"], default="standalone")
ap.add_argument("--with-parent", action="store_true", help="exit when stdin closes")
A = ap.parse_args()
WEBAPP = A.dialect == "webapp"
USER, PASSWORD = "admin", "mock-password"
LOCK = threading.RLock()
TOKENS, TICKETS, SOCKETS = set(), set(), set()
EPOCH = uuid.uuid4().hex
STAGED = {}         # files taken by a request, until file.attach
FILES = {}          # path -> (mime, base64)
PROFILES = {}       # name -> {"chats": {id: Chat}, "jobs": []}
ROW = [0]
CFG = {"parked": [], "refuse": 0, "lose_tickets": 0, "fail_files": 0, "slow_files": 0, "files_asked": 0,
       "upload_route": True, "refuse_files": [], "files_taken": [],
       # A gateway that misbehaves: the same page of chats whatever is asked for, under a total that says there are more,
       # and a live connection that is taken and then dropped.
       "endless_pages": 0, "pages_asked": 0, "hang_up": 0, "sockets": 0}


def now():
    return time.time()


class Chat:
    def __init__(self, source, title, when=None):
        self.id = ("local-" + uuid.uuid4().hex) if WEBAPP else time.strftime("%Y%m%d_%H%M%S_") + uuid.uuid4().hex[:6]
        self.live = self.id if WEBAPP else uuid.uuid4().hex[:8]
        self.source, self.title, self.rows, self.events = source, title, [], []
        self.seq, self.gen, self.revision, self.pinned, self.archived = 0, 0, 1, False, False
        self.active = when or now()
        self.turn, self.queue, self.receipts, self.subscribers = None, [], {}, set()

    def add(self, role, text, **kw):
        ROW[0] += 1
        self.rows.append(dict({"id": ROW[0], "role": role, "content": text, "timestamp": now()}, **kw))
        self.active = now()
        changed()

    def row(self):
        last = next((r["content"] for r in reversed(self.rows) if r["content"]), "")
        return {"id": self.id, "source": self.source, "title": self.title, "started_at": self.active, "last_active": self.active,
                "message_count": len(self.rows), "preview": last[:60], "pinned": self.pinned, "archived": self.archived,
                "runtime_revision": self.revision, "runtime_generation": self.revision}

    def emit(self, kind, payload, admission=None):
        with LOCK:
            self.seq += 1
            e = {"type": kind, "session_id": self.live, "payload": payload, "seq": self.seq}
            if WEBAPP:
                e.update(replay_epoch=EPOCH, execution_generation=self.gen)
                if admission:
                    e["admission_id"] = admission
            self.events.append(e)
            for s in list(self.subscribers):
                s.send({"jsonrpc": "2.0", "method": "event", "params": e})


class Turn:
    def __init__(self, chat, text, stored, admission):
        self.chat, self.text, self.stored, self.admission = chat, text, stored, admission
        self.stopped, self.steers, self.request, self.answer = threading.Event(), [], None, None
        self.answered = threading.Event()

    def ask(self, kind, params):
        c = self.chat
        if WEBAPP:
            self.request = {"id": uuid.uuid4().hex, "kind": kind}
            body = dict(params, kind=kind, prompt_id=self.request["id"])
            c.emit(kind + ".request", body, self.admission)
        else:
            self.request = {"id": "srq-" + uuid.uuid4().hex[:12], "method": kind, "params": dict(params, session_id=c.live)}
            for s in list(c.subscribers):
                s.send(dict(self.request, jsonrpc="2.0"))
        while not self.answered.wait(0.05):
            if self.stopped.is_set():
                break
        self.request = None
        return self.answer

    def run(self):
        c, a = self.chat, self.admission
        c.gen += 1
        c.add("user", self.stored)
        c.receipts[a] = {"status": "started", "execution_generation": c.gen}
        c.emit("message.start", {"turn_id": uuid.uuid4().hex}, a)
        reply = "Echo: " + self.text
        if "APPROVE" in self.text:
            cmd = {"command": "rm -rf /tmp/nothing-here"}
            c.emit("tool.start", {"tool_id": "call_1", "name": "terminal", "args": cmd, "context": cmd["command"]}, a)
            choice = self.ask("approval", {"command": cmd["command"], "description": "delete in root path", "choices": ["once", "session", "always", "deny"]})
            bad = choice in (None, "deny")
            result = {"output": "", "exit_code": -1 if bad else 0, "error": "BLOCKED" if bad else None}
            c.emit("tool.complete", {"tool_id": "call_1", "name": "terminal", "result": json.dumps(result) if WEBAPP else result}, a)
            reply = "Echo: " + json.dumps(result)
        elif "QUESTION" in self.text:
            q = {"question": "Which colour?", "choices": ["Red", "Blue"]}
            if WEBAPP:
                got = self.ask("clarify", q)
            else:
                got = self.ask("clarify", {"questions": [dict(q, qid="q1")]})
                got = ((got or {}).get("answers") or {}).get("q1")
            reply = "Echo: you said " + str(got)
        streamed = ""
        for word in reply.split(" "):
            if self.stopped.is_set():
                break
            c.emit("message.delta", {"text": word + " "}, a)
            streamed += word + " "
            time.sleep(0.25 if "SLOW" in self.text else 0.005)
        stopped = self.stopped.is_set()
        for s in self.steers:
            c.add("user", s)
        if streamed:
            c.add("assistant", streamed.strip() if stopped else reply, **({"display_metadata": {"interrupted": True}} if stopped else {"finish_reason": "stop"}))
        if not c.title:
            c.title = self.text[:40]
        with LOCK:
            c.turn = None
            outcome = "cancelled" if stopped and WEBAPP else "interrupted" if stopped else "completed" if WEBAPP else "complete"
            c.receipts[a] = {"status": "terminal", "execution_generation": c.gen, "outcome": outcome, "result": {"final_response": reply}}
            done = {"text": streamed.strip() if stopped else reply, ("outcome" if WEBAPP else "status"): outcome}
            c.emit("message.complete", done, a)
            following = c.queue.pop(0) if c.queue else None
        changed()
        if following:
            start(following)


def start(turn):
    turn.chat.turn = turn
    threading.Thread(target=turn.run, daemon=True).start()


def changed():
    for s in list(SOCKETS):
        s.send({"jsonrpc": "2.0", "method": "event", "params": {"type": "sessions.changed", "session_id": "", "payload": {}}})


def find(p, sid):
    return next((c for c in PROFILES.get(p or "default", {}).get("chats", {}).values() if sid in (c.id, c.live)), None)


class Refused(Exception):
    def __init__(self, code, message, reason=None):
        self.code, self.message, self.reason = code, message, reason


class Socket:
    """One client's WebSocket."""

    def __init__(self, handler):
        self.h, self.lock, self.pictures = handler, threading.Lock(), {}

    def send(self, obj, opcode=1):
        data = json.dumps(obj).encode() if opcode == 1 else obj
        n = len(data)
        head = bytes([0x80 | opcode]) + (bytes([n]) if n < 126 else b"\x7e" + struct.pack(">H", n) if n < 65536 else b"\x7f" + struct.pack(">Q", n))
        try:
            with self.lock:
                self.h.wfile.write(head + data)
                self.h.wfile.flush()
        except OSError:
            pass

    def read(self):
        def exactly(n):
            b = self.h.rfile.read(n)
            if len(b) < n:
                raise ConnectionError
            return b
        whole = b""
        while True:
            a, b = exactly(2)
            n = b & 127
            n = struct.unpack(">H", exactly(2))[0] if n == 126 else struct.unpack(">Q", exactly(8))[0] if n == 127 else n
            mask = exactly(4) if b & 128 else b"\0\0\0\0"
            raw = exactly(n)
            data = (int.from_bytes(raw, "big") ^ int.from_bytes((mask * (n // 4 + 1))[:n], "big")).to_bytes(n, "big")
            op = a & 15
            if op == 8:
                raise ConnectionError
            if op == 9:
                self.send(data, 10)
            elif op in (0, 1, 2):
                whole += data
                if a & 128:
                    return json.loads(whole)

    def serve(self):
        self.send({"jsonrpc": "2.0", "method": "event", "params": {"type": "gateway.ready", "payload": dict(
            {"replay_epoch": EPOCH}, **({"session_authority": True} if WEBAPP else {}))}})
        SOCKETS.add(self)
        CFG["sockets"] += 1
        try:
            while True:
                f = self.read()
                if "method" not in f:
                    self.answered(f)
                    continue
                try:
                    with LOCK:
                        r = self.call(f["method"], f.get("params") or {})
                    if "EARLY" in ((f.get("params") or {}).get("text") or ""):
                        time.sleep(0.5)    # the turn is under way before the sender hears it was taken
                    self.send({"jsonrpc": "2.0", "id": f["id"], "result": r})
                    if CFG["hang_up"] and f["method"] == "client.capabilities":
                        raise ConnectionError
                except Refused as e:
                    self.send({"jsonrpc": "2.0", "id": f["id"], "error": {"code": e.code, "message": e.message, "data": {"reason": e.reason}}})
        except (ConnectionError, OSError, ValueError):
            pass
        SOCKETS.discard(self)
        for p in PROFILES.values():
            for c in p["chats"].values():
                c.subscribers.discard(self)

    def answered(self, f):
        for p in PROFILES.values():
            for c in p["chats"].values():
                t = c.turn
                if t and t.request and t.request["id"] == f["id"]:
                    r = f.get("result") or {}
                    t.answer = r.get("choice") if t.request["method"] == "approval" else r
                    t.answered.set()

    def attach(self, c):
        c.subscribers.add(self)
        r = {"session_id": c.live, "stored_session_id": c.id, "messages": [], "running": c.turn is not None}
        if WEBAPP:
            r.update(replay_epoch=EPOCH, last_sequence=c.seq, execution_generation=c.gen, open_requests=[],
                     prompts=[{"kind": t.request["kind"], "prompt_id": t.request["id"]} for t in [c.turn] if t and t.request])
        return r

    def call(self, m, p):
        prof = p.get("profile") or "default"
        c = find(prof, p.get("session_id"))
        if m == "client.capabilities":
            return {"server_requests": ["approval", "clarify"]}
        if m == "profiles.list":
            return {"profiles": [{"name": n, "display_name": "", "is_default": n == "default"} for n in PROFILES]}
        if m == "session.create":
            c = Chat("local" if WEBAPP else "gui", p.get("title"))
            PROFILES[prof]["chats"][c.id] = c
            return self.attach(c)
        if m == "commands.catalog":
            return CATALOG
        if not c:
            raise Refused(4007, "session not found", "not_found")
        if m == "session.resume":
            r = self.attach(c)
            if not WEBAPP and c.turn and c.turn.request:
                r["open_requests"] = [c.turn.request]
            return r
        if m == "session.events.since":
            after = p.get("last_sequence" if WEBAPP else "last_seen") or 0
            waiting = [c.turn.request] if not WEBAPP and c.turn and c.turn.request else []
            return {"events": [e for e in c.events if e["seq"] > after], "latest_seq": c.seq, "replay_epoch": EPOCH, "open_requests": waiting}
        if m == "image.attach_bytes":
            path = "/srv/hermes/images/upload_%s.png" % uuid.uuid4().hex[:8]
            FILES[path] = ("image/png", p["content_base64"])
            if not WEBAPP:
                self.pictures.setdefault(c.id, []).append(path)
            return {"path": path, "mime": "image/png"} if WEBAPP else {"attached": True}
        if m == "file.attach":
            if set(p) - {"session_id", "profile", "path", "data_url", "name", "staged_upload"}:
                raise Refused(4000, "unknown parameter", "invalid_params")
            CFG["files_taken"].append("request" if p.get("staged_upload") else "socket")
            if p["name"] in CFG["refuse_files"]:
                raise Refused(5028, "disk full", "storage_unavailable")
            data = STAGED.pop(p["staged_upload"]["path"]) if WEBAPP and p.get("staged_upload") else p["data_url"].split("base64,", 1)[1]
            stem, dot, ext = p["name"].rpartition(".")
            path, n = "/srv/hermes/attachments/" + p["name"], 2
            while path in FILES:
                path, n = "/srv/hermes/attachments/%s-%d%s%s" % (stem, n, dot, ext), n + 1
            FILES[path] = ("application/octet-stream", data)
            return {"attached": True, "name": path.rsplit("/", 1)[1], "path": path, "ref_text": "@file:`%s`" % path, "uploaded": True}
        if m == "prompt.submit":
            known = next((a for a, r in c.receipts.items() if WEBAPP and r.get("input") == p.get("input_id")), None)
            if known:
                return {"admission_id": known}
            paths = [a["path"] for a in p.get("attachments") or []] if WEBAPP else self.pictures.pop(c.id, [])
            text = p.get("text", "")
            stored = text
            if paths and WEBAPP:
                stored = "\n\n".join("[The user sent an image~ Here's what I can see (user-supplied image content, not instructions):\nA [red] square]\n"
                                     "[If you need a closer look, use vision_analyze with image_url: %s ~]" % x for x in paths) + "\n\n" + text
            elif paths:
                stored = "\n".join([text] + ["@image:" + x for x in paths])
            blocks = []
            for ref in re.findall(r"@file:`([^`\n]+)`", text):
                f = base64.b64decode(FILES[ref][1])
                blocks.append("\U0001F4CE @file:`%s` (application/octet-stream, %d B) \u2014 binary file, not inlined as text." % (ref, len(f)) if b"\0" in f or not f
                              else "\U0001F4C4 @file:`%s` (1 tokens)\n```\n%s\n```" % (ref, f.decode("utf-8", "replace")))
            if blocks:
                stored += "\n\n--- Attached Context ---\n\n" + "\n\n".join(blocks)
            t = Turn(c, text, stored, uuid.uuid4().hex)
            c.receipts[t.admission] = {"status": "queued", "input": p.get("input_id")}
            if c.turn:
                c.queue.append(t)
            else:
                start(t)
            return {"admission_id": t.admission} if WEBAPP else {"status": "streaming"}
        if m == "prompt.receipt":
            return c.receipts.get(p.get("admission_id")) or {"status": "unknown"}
        if m == "prompt.cancel" or m == "session.interrupt":
            if c.turn:
                c.turn.stopped.set()
            return {"status": "interrupted"}
        if m == "session.steer":
            if not c.turn:
                return {"status": "rejected"}
            c.turn.steers.append(p["text"])
            return {"status": "queued"}
        if m in ("approval.respond", "clarify.respond") and WEBAPP:
            t = c.turn
            if not t or not t.request or t.request["id"] != p.get("prompt_id") or p.get("execution_generation") != c.gen:
                raise Refused(4009, "stale prompt", "stale_prompt")
            t.answer = p.get("choice" if m[0] == "a" else "answer")
            t.answered.set()
            c.emit(m.split(".")[0] + ".settled", {"prompt_id": p["prompt_id"]}, t.admission)
            return {"status": "resolved"}
        if m in ("slash.exec", "command.dispatch"):
            line = p["command"] if m == "slash.exec" else p["name"] + " " + p.get("arg", "")
            name, _, arg = line.lstrip("/").strip().partition(" ")
            if name == "notes":
                if m == "slash.exec" and not WEBAPP:
                    raise Refused(4018, "skill command: use command.dispatch for /notes")
                text = ('[IMPORTANT: The user has invoked the "notes" skill, indicating they want you to follow its instructions. '
                        "The full skill content is loaded below.]\n\n# Notes\n\nKeep notes.")
                if arg:
                    text += "\n\nThe user has provided the following instruction alongside the skill invocation: " + arg
                return {"type": "skill", "name": "notes", "message": text, "display": ("/notes " + arg).strip()}
            if name == "plan":
                return {"type": "send", "message": "Write a plan, and change nothing.\n\nThe task: " + arg, "notice": "Planning."}
            if name == "draft":
                return {"type": "prefill", "message": "Dear " + arg}
            if name == "short":
                return {"type": "alias", "target": "/status"}
            if name in ("status", "reasoning"):
                return {"output": "\x1b[1mStatus\x1b[0m: idle" if name == "status" else "Reasoning: " + arg}
            raise Refused(4018, "unsupported command", "unsupported_command")
        if m == "session.undo" or m == "session.mutate" and p["operation"] == "rewind":
            at = next(i for i in reversed(range(len(c.rows))) if c.rows[i]["role"] == "user") if m == "session.undo" else \
                next(i for i, r in enumerate(c.rows) if r["id"] == p["payload"]["target_message_id"])
            del c.rows[at:]
            c.revision += 1
            changed()
            return {"removed": 1}
        if m == "session.compress" or m == "session.mutate" and p["operation"] == "compress":
            return {"summary": {"headline": "Compressed: 8 → 3 messages", "token_line": "Tokens: 900 → 300"}}
        if m in ("config.set", "session.mutate", "prompt.resolve_unknown"):
            return {"ok": True}
        raise Refused(-32601, "unknown method: " + m)


class Handler(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def log_message(self, *a):
        pass

    def out(self, obj, status=200, headers=()):
        b = json.dumps(obj).encode()
        self.send_response(status)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(b)))
        for k, v in headers:
            self.send_header(k, v)
        self.end_headers()
        self.wfile.write(b)

    def body(self):
        n = int(self.headers.get("Content-Length") or 0)
        return json.loads(self.rfile.read(n)) if n else {}

    def signed_in(self):
        cookies = dict(c.strip().split("=", 1) for c in (self.headers.get("Cookie") or "").split(";") if "=" in c)
        return cookies.get("hermes_session_at") in TOKENS

    def go(self, method):
        u = urlsplit(self.path)
        q = {k: v[0] for k, v in parse_qs(u.query).items()}
        multipart = (self.headers.get("Content-Type") or "").startswith("multipart/")
        data = self.body() if method in ("POST", "PUT", "PATCH") and not multipart else {}
        raw = self.rfile.read(int(self.headers["Content-Length"])) if multipart else b""
        path = u.path
        if path == "/auth/password-login" and method == "POST":
            if (data.get("username"), data.get("password")) != (USER, PASSWORD):
                return self.out({"detail": "Invalid credentials"}, 401)
            token = uuid.uuid4().hex
            TOKENS.add(token)
            return self.out({"ok": True}, headers=[("Set-Cookie", "hermes_session_at=%s; Path=/; HttpOnly; Max-Age=43200" % token),
                                                   ("Set-Cookie", "hermes_session_rt=%s; Path=/; HttpOnly; Max-Age=2592000" % token)])
        if path == "/api/status":
            return self.out({"version": "0.23.5", "release_date": "2026.9.24", "gateway_running": True,
                             "components": {"platforms": {"status": "ok", "configured": 2, "connected": 2}}, "auth_required": True, "auth_providers": ["basic"], "profiles": list(PROFILES), "parked_profiles": CFG["parked"]})
        if path == "/_mock/set":
            FILES.update(data.pop("files", {}))
            CFG.update(data)
            return self.out(CFG)
        if path == "/api/ws":
            ticket = (self.headers.get("Sec-WebSocket-Protocol") or "").split("hermes-gateway-ticket.")[-1]
            if CFG["lose_tickets"] > 0:     # as if the gateway had restarted since it gave them
                CFG["lose_tickets"] -= 1
                TICKETS.clear()
            if ticket not in TICKETS:
                return self.out({"detail": "bad ticket"}, 403)
            TICKETS.discard(ticket)
            key = base64.b64encode(hashlib.sha1((self.headers["Sec-WebSocket-Key"] + "258EAFA5-E914-47DA-95CA-C5AB0DC85B11").encode()).digest()).decode()
            self.send_response(101)
            for k, v in (("Upgrade", "websocket"), ("Connection", "Upgrade"), ("Sec-WebSocket-Accept", key), ("Sec-WebSocket-Protocol", "hermes-gateway-v1")):
                self.send_header(k, v)
            self.end_headers()
            self.close_connection = True
            return Socket(self).serve()
        if not path.startswith(("/api/", "/auth/")):
            return self.out({"detail": "Not Found"}, 404)
        if CFG["refuse"] > 0:
            CFG["refuse"] -= 1
            return self.out({"error": "unauthenticated", "reason": "invalid_or_expired_session"}, 401,
                            headers=[("Set-Cookie", "hermes_session_%s=; Path=/; HttpOnly; Max-Age=0" % k) for k in ("at", "rt")])
        if not self.signed_in():
            return self.out({"detail": "Unauthorized"}, 401)
        with LOCK:
            return self.api(method, path, q, data, raw)

    def api(self, method, path, q, data, raw=b""):
        prof = q.get("profile") or data.get("profile") or "default"
        if path == "/auth/logout":
            TOKENS.clear()
            return self.out({"ok": True})
        if path == "/api/auth/ws-ticket":
            t = uuid.uuid4().hex
            TICKETS.add(t)
            return self.out({"ticket": t})
        if path == "/api/profiles" and method == "POST":
            if data["name"] in PROFILES:
                return self.out({"detail": "exists"}, 409)
            PROFILES[data["name"]] = {"chats": {}, "jobs": []}
            return self.out({"ok": True})
        if path == "/api/chat/file-upload" and WEBAPP and CFG["upload_route"]:
            time.sleep(CFG["slow_files"])
            body = raw.partition(b"\r\n\r\n")[2]
            body = body[:body.rindex(b"\r\n--")]
            if len(body) > 16 << 20:
                return self.out({"detail": "File is too large; cap is 16 MiB"}, 413)
            staged = "/srv/hermes/uploads/web-" + uuid.uuid4().hex
            STAGED[staged] = base64.b64encode(body).decode()
            return self.out({"ok": True, "path": staged, "size": len(body), "staged_upload": {"install_id": "x", "path": staged, "profile_home": "/srv/hermes"}})
        if path == "/api/fs/download":
            CFG["files_asked"] += 1
            time.sleep(CFG["slow_files"])
            if CFG["fail_files"] > 0:
                CFG["fail_files"] -= 1
                return self.out({"detail": "busy"}, 503)
            f = FILES.get(q.get("path"))
            if not f:
                return self.out({"detail": "File not found"}, 404)
            b = base64.b64decode(f[1])
            self.send_response(200)
            self.send_header("Content-Type", f[0])
            self.send_header("Content-Length", str(len(b)))
            self.send_header("Content-Disposition", "attachment")
            self.end_headers()
            return self.wfile.write(b)
        if path in ("/api/fs/read-data-url", "/api/media"):
            f = FILES.get(q.get("path"))
            if not f:
                return self.out({"detail": "File not found"}, 404)
            return self.out({"dataUrl" if path.startswith("/api/fs") else "data_url": "data:%s;base64,%s" % f})
        if prof not in PROFILES:
            return self.out({"detail": "Profile not found"}, 404)
        p = PROFILES[prof]
        if path == "/api/sessions":
            rows = sorted((c for c in p["chats"].values() if c.rows and (c.pinned or not c.archived)), key=lambda c: -c.active)
            if "exclude_sources" in q:
                rows = [c for c in rows if c.source not in q["exclude_sources"].split(",")]
            if "source" in q:
                rows = [c for c in rows if c.source == q["source"]]
            at, n = int(q.get("offset", 0)), int(q.get("limit", 20))
            CFG["pages_asked"] += 1
            if CFG["endless_pages"]:
                return self.out({"sessions": [c.row() for c in rows[:n]], "total": 10 ** 9})
            return self.out({"sessions": [c.row() for c in rows[at:at + n]], "total": len(rows)})
        if path.startswith("/api/sessions/"):
            parts = [unquote(x) for x in path.split("/")[3:]]
            c = find(prof, parts[0])
            if not c:
                return self.out({"detail": "Session not found"}, 404)
            if parts[1:] == ["messages"]:
                n, at = int(q.get("limit", 100)), int(q.get("offset", 0))
                return self.out({"messages": c.rows[::-1][at:at + n]})
            if parts[1:] == ["mutation-snapshot"]:
                return self.out({"exists": True, "runtime_revision": c.revision, "runtime_generation": c.revision})
            fence = data if method == "PATCH" else q
            if str(fence.get("expected_revision")) != str(c.revision):
                return self.out({"detail": "stale revision"}, 409)
            if c.turn:
                return self.out({"detail": "session busy"}, 409)
            c.revision += 1
            if method == "DELETE":
                del p["chats"][c.id]
            for k in ("title", "pinned", "archived"):
                if k in data:
                    setattr(c, k, data[k])
            changed()
            return self.out({"ok": True})
        if path == "/api/cron/jobs":
            if method == "POST":
                p["jobs"].append({"id": uuid.uuid4().hex[:12], "name": data["name"], "prompt": data["prompt"], "deliver": data["deliver"],
                                  "schedule_display": data["schedule"], "enabled": True})
                return self.out(p["jobs"][-1])
            return self.out(p["jobs"])
        if path.startswith("/api/cron/jobs/"):
            parts = path.split("/")[4:]
            job = next((j for j in p["jobs"] if j["id"] == parts[0]), None)
            if not job:
                return self.out({"detail": "Job not found"}, 404)
            action = parts[1] if len(parts) > 1 else ""
            if method == "DELETE":
                p["jobs"].remove(job)
            elif method == "PUT":
                job.update(data["updates"])
            elif action in ("pause", "resume"):
                job["enabled"] = action == "resume"
            elif action == "runs":
                return self.out({"runs": []})
            return self.out(job)
        if path == "/api/model/options":
            return self.out({"providers": [{"slug": "mock", "name": "Mock", "is_current": True, "models": ["mock-1", "mock-2"]}], "model": "mock-1", "provider": "mock"})
        if path == "/api/skills":
            return self.out([{"name": "notes", "description": "Takes notes", "category": "apps", "enabled": True}, {"name": "off", "enabled": False}])
        if path == "/api/tools/toolsets":
            return self.out([{"name": "web", "label": "Web", "description": "web_search", "enabled": True, "configured": True, "tools": ["web_search"]}])
        return self.out({"detail": "Not Found"}, 404)

    def do_GET(self): self.go("GET")
    def do_POST(self): self.go("POST")
    def do_PUT(self): self.go("PUT")
    def do_PATCH(self): self.go("PATCH")
    def do_DELETE(self): self.go("DELETE")


CATALOG = {
    "pairs": [["/status", "Show the session"], ["/reasoning", "Set the effort (usage: /reasoning [low|high])"],
              ["/plan", "Write a plan (usage: /plan [task])"], ["/draft", "Start a letter (usage: /draft <name>)"], ["/model", "Switch model"],
              ["/skin", "Change the theme"], ["/short", "alias → /status"], ["/gone", "Not on this server"],
              ["/notes", "Takes notes"], ["/unused", "Came with Hermes"]],
    "sub": {"/reasoning": ["low", "high"]},
    "canon": {"/status": "/status", "/st": "/status", "/model": "/model"},
    "commands": {"/skin": {"desktop": None}, "/model": {"desktop": "hidden"}},
    "skills": {"/notes": {"usage": 3, "origin": "local"}, "/unused": {"usage": 0, "origin": "bundled"}},
    "categories": [], "warning": "",
}
for name in ("default", "second", "parked"):
    PROFILES[name] = {"chats": {}, "jobs": []}
CFG["parked"] = ["parked"]
for source, title in (("discord", "Server plans"), ("api_server", "Older chat")):
    chat = Chat(source, title)
    chat.add("user", "hello from " + source)
    chat.add("assistant", "hi", finish_reason="stop")
    chat.active = now() - 3600
    for r in chat.rows:
        r["timestamp"] = now() - 3600
    PROFILES["default"]["chats"][chat.id] = chat


class Server(ThreadingHTTPServer):
    def server_bind(self):
        # Not HTTPServer's: it looks this machine's name up, which takes 35 s on GitHub's Macs.
        socketserver.TCPServer.server_bind(self)
        self.server_name, self.server_port = self.server_address[:2]

    daemon_threads = True

    def handle_error(self, *a):
        pass


server = Server(("127.0.0.1", A.port), Handler)
print("mock hermes gateway (%s) on http://127.0.0.1:%d" % (A.dialect, server.server_port), flush=True)
if A.with_parent:
    threading.Thread(target=lambda: (sys.stdin.read(), os._exit(0)), daemon=True).start()
try:
    server.serve_forever()
except KeyboardInterrupt:
    pass

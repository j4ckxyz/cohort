import Foundation

// Probe a Hermes gateway over the WebSocket. Credentials come from files and are never printed.
//   gateway-probe --url URL --username-file F --password-file F --stage read          (changes nothing)
//   gateway-probe … --stage full --allow-writes                                       (lab only: sends messages)
//   gateway-probe … --stage show --session ID                                         (one chat's structure, no text)

setvbuf(stdout, nil, _IOLBF, 0)
let args = CommandLine.arguments
func option(_ n: String) -> String? { args.firstIndex(of: n).flatMap { $0 + 1 < args.count ? args[$0 + 1] : nil } }
func secret(_ n: String) -> String {
    guard let p = option(n), let s = try? String(contentsOfFile: p, encoding: .utf8) else { print("missing \(n)"); exit(2) }
    return s.trimmingCharacters(in: .newlines)
}
guard let base = option("--url").flatMap(URL.init(string:)) else { print("missing --url"); exit(2) }
let stage = option("--stage") ?? "read"
var failures = 0
func step(_ name: String, _ ok: Bool, _ detail: String = "") {
    if !ok { failures += 1 }
    print("\(ok ? "PASS" : "FAIL")  \(name)\(detail.isEmpty ? "" : ": \(detail)")")
}
func keys(_ j: JSON) -> String { j.keys.sorted().joined(separator: ",") }

let auth = SignIn(base: base)
let (statusCode, statusJSON) = try await auth.request("GET", "/api/status")
let status = statusJSON as? JSON ?? [:]
step("status", statusCode == 200, "\(statusCode) version=\(status["version"] ?? "?") auth_required=\(status["auth_required"] ?? "?") providers=\(status["auth_providers"] ?? "?")")

// No session yet, so a ticket must be refused.
let (refused, _) = try await auth.request("POST", "/api/auth/ws-ticket")
step("a ticket needs sign-in", refused == 401, "\(refused)")
do {
    try await auth.signIn(username: secret("--username-file"), password: secret("--password-file"))
    step("password sign-in", true, "cookies: \(auth.cookieNames.map { $0.replacingOccurrences(of: "_[0-9a-f]{16}$", with: "_<gateway>", options: .regularExpression) }.joined(separator: ", "))")
} catch { step("password sign-in", false, "\(error)"); exit(1) }

func connect(sendOrigin: Bool = false) async throws -> Socket {
    let s = Socket(base: base, ticket: try await auth.ticket(), sendOrigin: sendOrigin)
    await s.listen()
    return s
}
var socket = try await connect()
var about: JSON = [:]
/// `hermes serve` / `hermes dashboard` run chats themselves and lack the gateway's own methods.
var standalone = false
do {
    about = try await socket.call("runtime.describe")
    step("socket, no Origin header", true, "subprotocol=\(await socket.subprotocol ?? "none")")
} catch {
    let missing = "\(error)".hasPrefix("-32601")
    standalone = missing
    step("socket, no Origin header", missing, missing ? "connected, but this is a standalone serve/dashboard, not the gateway's Webapp" : "\(error) \(await socket.closed ?? "")")
    if !missing { exit(1) }
}
print("      capabilities: \((about["capabilities"] as? [String] ?? []).joined(separator: " "))")
let create = about["session_create"] as? JSON ?? [:]
print("      create sources: \(create["sources"] ?? "?")")
do {
    let c = try await socket.call("client.capabilities", ["server_requests": true])
    step("client.capabilities", true, keys(c))
} catch { step("client.capabilities", false, "\(error)") }

func list(_ p: JSON) async throws -> [JSON] { (try await socket.call("session.list", p))["sessions"] as? [JSON] ?? [] }
do {
    let p = try await socket.call("profiles.list", ["include_sessions": false])
    let rows = p["profiles"] as? [JSON] ?? []
    step("profiles.list", true, "\(rows.count) profiles; fields: \(rows.first.map(keys) ?? "-")")
} catch { step("profiles.list", false, "\(error)") }

var stored: [JSON] = []
do {
    stored = try await list(standalone ? ["limit": 200] : ["scope": "stored", "picker": true, "limit": 200])
    var bySource: [String: Int] = [:]
    for r in stored { bySource[r["source"] as? String ?? "?", default: 0] += 1 }
    step("session.list", true, "\(stored.count) chats \(bySource.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" }.joined(separator: " "))")
    print("      fields: \(stored.first.map(keys) ?? "-")")
} catch { step("session.list", false, "\(error)") }
do {
    let r = try await auth.request("GET", "/api/sessions?limit=5")
    step("REST /api/sessions with the same sign-in", r.0 == 200, "\(r.0)")
} catch { step("REST /api/sessions", false, "\(error)") }

func id(_ r: JSON) -> String { r["session_id"] as? String ?? r["id"] as? String ?? "" }
func transcript(_ sid: String) async {
    if standalone {
        do {
            let (code, json) = try await auth.request("GET", "/api/sessions/\(sid)/messages?limit=50")
            let rows = (json as? JSON)?["messages"] as? [JSON] ?? []
            step("REST messages", code == 200, "\(code), \(rows.count) rows; fields: \(rows.first.map(keys) ?? "-")")
        } catch { step("REST messages", false, "\(error)") }
        return
    }
    do {
        let t = try await socket.call("session.transcript", ["session_id": sid, "limit": 50, "order": "latest"])
        let rows = t["rows"] as? [JSON] ?? []
        step("session.transcript", true, "\(rows.count) rows, more=\(!(t["next_cursor"] is NSNull)); fields: \(rows.first.map(keys) ?? "-")")
    } catch { step("session.transcript", false, "\(error)") }
}
/// Opening a chat subscribes this connection to its events. It starts no agent and posts nothing.
func open(_ sid: String, _ label: String) async -> JSON? {
    do {
        let s = try await socket.call("session.resume", ["session_id": sid])
        step("open \(label)", true, "\(s["message_count"] ?? "?") messages, running=\(s["running"] ?? "?"), prompts=\((s["prompts"] as? [Any])?.count ?? 0), last_sequence=\(s["last_sequence"] ?? "?")")
        return s
    } catch { step("open \(label)", false, "\(error)"); return nil }
}
func detach(_ s: JSON) async {
    _ = try? await socket.call("session.detach", ["session_id": s["session_id"]!, "subscription_id": s["subscription_id"]!])
}

if stage == "read" {
    // One chat of each kind, newest first.
    for source in Set(stored.compactMap { $0["source"] as? String }).sorted() {
        guard let row = stored.first(where: { $0["source"] as? String == source }) else { continue }
        print("--- \(source)")
        await transcript(id(row))
    }
}

if stage == "show", let sid = option("--session") {
    await transcript(sid)
    if let s = await open(sid, "chat") { await detach(s) }
}

if stage == "open" {
    for source in (option("--sources") ?? "discord,telegram,cli,tui,api_server").split(separator: ",").map(String.init) {
        guard let row = stored.first(where: { $0["source"] as? String == source }) else { print("SKIP  no \(source) chat"); continue }
        if let s = await open(id(row), source) { await detach(s) }
    }
}

if stage == "standalone", standalone {
    guard args.contains("--allow-writes"), let sid = option("--session") else { print("needs --session and --allow-writes"); exit(2) }
    do {
        let s = try await socket.call("session.resume", ["session_id": sid])
        let live = s["session_id"] as? String ?? ""
        step("open", true, "live id differs from stored: \(live != sid); \(s["message_count"] ?? "?") messages; \(keys(s))")
        func done(_ n: Double) async -> Bool { await socket.wait(n) { e, _ in e.contains { $0["session_id"] as? String == live && $0["type"] as? String == "message.complete" } } }
        func said() async -> String { "\((await socket.events.last { $0["type"] as? String == "message.complete" }?["payload"] as? JSON)?["text"] ?? "none")" }
        for text in ["Sent through serve", "APPROVE please", "QUESTION please"] {
            await socket.clear()
            let r = try await socket.call("prompt.submit", ["session_id": live, "text": text])
            print("      \(text): \(r["status"] ?? r["forwarded"] ?? "?")")
            if text != "Sent through serve" {
                _ = await socket.wait(40) { _, r in !r.isEmpty }
                if let q = await socket.requests.first {
                    let p = q["params"] as? JSON ?? [:]
                    step("\(q["method"] ?? "?") request", true, keys(p))
                    let qid = (p["questions"] as? [JSON])?.first?["qid"] as? String ?? ""
                    try await socket.answer(q, q["method"] as? String == "approval" ? ["choice": "deny"] : ["answers": [qid: "Blue"], "outcome": "submitted"])
                } else { step("request arrived", false, (await socket.events.compactMap { $0["type"] as? String }).joined(separator: " ")) }
            }
            let ok = await done(60)
            step("finished", ok, "\(await said().prefix(90))")
        }
    } catch { step("standalone", false, "\(error)") }
}

if stage == "restart" {
    // Lab only: waits while the gateway is restarted by hand, with the same sign-in, then reopens.
    guard args.contains("--allow-writes") else { print("needs --allow-writes"); exit(2) }
    let names = ((try? await socket.call("profiles.list", ["include_sessions": false]))?["profiles"] as? [JSON] ?? []).compactMap { $0["name"] as? String }
    print("      profiles: \(names)")
    for name in names {
        do {
            let s = try await socket.call("session.create", ["request_id": UUID().uuidString, "source": "gui", "profile": name])
            let sid = s["session_id"] as? String ?? ""
            await socket.clear()
            _ = try await socket.call("prompt.submit", ["session_id": sid, "input_id": UUID().uuidString, "text": "Hi", "profile": name])
            let ok = await socket.wait(60) { e, _ in e.contains { $0["session_id"] as? String == sid && $0["type"] as? String == "message.complete" } }
            step("chat on profile \(name)", ok)
        } catch { step("chat on profile \(name)", false, "\(error)") }
    }
    let s = try await socket.call("session.create", ["request_id": UUID().uuidString, "source": "gui"])
    let sid = s["session_id"] as? String ?? ""
    let submission = UUID().uuidString
    _ = try await socket.call("prompt.submit", ["session_id": sid, "input_id": submission, "text": "SLOW one two three four five six seven eight"])
    print("RESTART NOW")
    for _ in 0..<600 { if await socket.closed != nil { break }; try await Task.sleep(for: .milliseconds(100)) }
    step("socket closed by the restart", await socket.closed != nil, await socket.closed ?? "")
    var back = false
    for _ in 0..<60 where !back {
        try await Task.sleep(for: .seconds(1))
        if let n = try? await connect(), (try? await n.call("runtime.describe", [:], timeout: 5)) != nil { socket = n; back = true }
    }
    step("same sign-in works after a restart", back)
    if back {
        let again = try await socket.call("session.resume", ["session_id": sid])
        let missed = try? await socket.call("session.events.since", ["session_id": sid, "last_sequence": 1, "replay_epoch": s["replay_epoch"] ?? ""])
        step("replay reports it can't, so reload", missed?["snapshot_required"] as? Bool == true)
        print("      running=\(again["running"] ?? "?") messages=\(again["message_count"] ?? "?") pending=\((again["pending"] as? [JSON] ?? []).map { "\($0["status"] ?? "?")" })")
        // The same submission id must not run the message a second time.
        do {
            let r = try await socket.call("prompt.submit", ["session_id": sid, "input_id": submission, "text": "SLOW one two three four five six seven eight"])
            print("      resent with the same id: status=\(r["status"] ?? "?") outcome=\(r["outcome"] ?? "?")")
        } catch { print("      resent with the same id: \(error)") }
    }
}

if stage == "full" {
    guard args.contains("--allow-writes") else { print("full sends messages: add --allow-writes"); exit(2) }
    func send(_ sid: String, _ text: String) async throws -> JSON {
        try await socket.call("prompt.submit", ["session_id": sid, "input_id": UUID().uuidString, "text": text])
    }
    func finished(_ sid: String, _ seconds: Double = 60) async -> Bool {
        await socket.wait(seconds) { e, _ in e.contains { $0["session_id"] as? String == sid && $0["type"] as? String == "message.complete" } }
    }
    func summary() async -> String {
        var n: [String: Int] = [:]
        for e in await socket.events { n[e["type"] as? String ?? "?", default: 0] += 1 }
        return n.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" }.joined(separator: " ")
    }
    func reply(_ sid: String) async -> String {
        let p = await socket.events.last { $0["session_id"] as? String == sid && $0["type"] as? String == "message.complete" }?["payload"] as? JSON
        return "\(p?["text"] ?? p?["content"] ?? p.map(keys) ?? "none")"
    }

    print("--- new chat")
    var mine = ""
    do {
        let s = try await socket.call("session.create", ["request_id": UUID().uuidString, "source": "gui"])
        mine = s["session_id"] as? String ?? ""
        step("session.create", true)
        let r = try await send(mine, option("--text") ?? "Hello from the probe")
        step("prompt.submit", true, "status=\(r["status"] ?? "?")")
        step("reply streamed", await finished(mine), "\(await summary())")
        print("      reply: \(await reply(mine).prefix(80))")
    } catch { step("new chat", false, "\(error)") }

    // On the shared gateway these are events, answered with a method; the server requests are for older paths.
    func prompted(_ type: String, _ text: String, _ field: String, _ answer: String) async {
        print("--- \(type)")
        await socket.clear()
        do {
            _ = try await send(mine, text)
            let asked = await socket.wait(40) { e, r in e.contains { $0["type"] as? String == type } || !r.isEmpty }
            let event = await socket.events.first { $0["type"] as? String == type }
            let payload = event?["payload"] as? JSON ?? [:]
            let seen = await summary()
            step("\(type) arrived", asked && event != nil, event == nil ? seen : "event: \(keys(event!)); payload: \(keys(payload))")
            guard let event else { return }
            let generation = event["execution_generation"] ?? payload["execution_generation"]
            let prompt = payload["prompt_id"] ?? payload["request_id"]
            // A wrong generation must be refused.
            do {
                _ = try await socket.call(field == "choice" ? "approval.respond" : "clarify.respond",
                    ["session_id": mine, "execution_generation": 9999, "prompt_id": prompt ?? "", field: answer])
                step("a stale answer is refused", false)
            } catch { step("a stale answer is refused", true, "\(error)") }
            let r = try await socket.call(field == "choice" ? "approval.respond" : "clarify.respond",
                ["session_id": mine, "execution_generation": generation ?? 0, "prompt_id": prompt ?? "", field: answer])
            step("answered", true, "\(r)".replacingOccurrences(of: "\n", with: " "))
            let done = await finished(mine)
            step("run finished", done, "\(await reply(mine).prefix(140))")
        } catch { step(type, false, "\(error)") }
    }
    await prompted("approval.request", "APPROVE please", "choice", "deny")
    await prompted("clarify.request", "QUESTION please", "answer", "Blue")

    if let sid = option("--session") {
        print("--- \(option("--label") ?? "another platform's chat")")
        await socket.clear()
        await transcript(sid)
        if let s = await open(sid, "it") {
            do {
                let r = try await send(s["session_id"] as? String ?? sid, "Sent from the probe")
                step("reply into it", true, "status=\(r["status"] ?? "?")")
                let done = await finished(s["session_id"] as? String ?? sid)
                let text = await reply(s["session_id"] as? String ?? sid)
                step("it answered", done && text != "<null>" && !text.isEmpty && text != "none", "\(await summary()) reply: \(text.prefix(60))")
            } catch { step("reply into it", false, "\(error)") }
            await detach(s)
        }
    }

    if let pidFile = option("--proxy-pid"), let pid = (try? String(contentsOfFile: pidFile, encoding: .utf8)).flatMap({ Int32($0) }) {
        print("--- dropped connection")
        await socket.clear()
        do {
            let s = try await socket.call("session.resume", ["session_id": mine])
            _ = try await send(mine, "SLOW one two three four five six")
            _ = await socket.wait(20) { e, _ in e.contains { $0["type"] as? String == "message.delta" } }
            let seen = await socket.events.compactMap { $0["session_id"] as? String == mine ? $0["seq"] as? Int : nil }.max() ?? s["last_sequence"] as? Int ?? 0
            print("      event fields: \(await socket.events.last.map(keys) ?? "-")")
            kill(pid, SIGUSR1)
            for _ in 0..<60 { if await socket.closed != nil { break }; try await Task.sleep(for: .milliseconds(50)) }
            step("connection dropped mid-reply", await socket.closed != nil, "\(await socket.closed ?? "still open"), last seq \(seen)")
            try await Task.sleep(for: .seconds(3))   // long enough to miss some of the reply
            socket = try await connect()
            _ = try await socket.call("client.capabilities", ["server_requests": true])
            // Replay first, then resume: resuming sends whatever was published in between.
            let missed = try await socket.call("session.events.since", ["session_id": mine, "last_sequence": seen, "replay_epoch": s["replay_epoch"] ?? ""])
            let replayed = missed["events"] as? [JSON] ?? []
            step("missed events replayed", missed["snapshot_required"] as? Bool == false && !replayed.isEmpty, "\(replayed.count) events, truncated=\(missed["truncated"] ?? "?")")
            let again = try await socket.call("session.resume", ["session_id": mine])
            step("reopened", true, "running=\(again["running"] ?? "?") generation=\(again["execution_generation"] ?? "?")")
            let done = await finished(mine, 40)
            step("reply finished after reconnecting", done || replayed.contains { $0["type"] as? String == "message.complete" }, "\(await reply(mine).prefix(60))")
        } catch { step("dropped connection", false, "\(error)") }
    }

    print("--- ticket reuse")
    do {
        let t = try await auth.ticket()
        let one = Socket(base: base, ticket: t); await one.listen(); _ = try await one.call("runtime.describe")
        let two = Socket(base: base, ticket: t); await two.listen()
        do { _ = try await two.call("runtime.describe"); step("a ticket works once", false) } catch { step("a ticket works once", true, await two.closed ?? "") }
        await one.close()
    } catch { step("ticket", false, "\(error)") }
}
await socket.close()
print(failures == 0 ? "ALL PASSED" : "\(failures) FAILED")
exit(failures == 0 ? 0 : 1)

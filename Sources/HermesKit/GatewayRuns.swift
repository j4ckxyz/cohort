import Foundation

/// A chat this connection is attached to.
final class GatewayLive {
    let profile: String
    /// The chat's id in lists and history.
    let stored: String
    /// Its id on the socket (the same one on a webapp).
    var live: String
    /// The socket generation it was last attached on.
    var attachedOn = 0
    /// Which run of the server process, or of this chat's event stream, `lastSeq` counts in.
    var epoch: String?
    var lastSeq = 0
    var executionGeneration: Int?
    var running = false
    var runs: [GatewayRun] = []
    /// Frames that arrived while a submit was on its way, before anyone knows whose they are.
    var held: [JSONValue]?
    /// What `config.set` was last told, on servers that keep the model with the live chat.
    var model: ModelChoice?
    /// Open server requests (standalone): id → what was asked and, for several questions, the answers so far.
    var asked: [String: (method: String, params: JSONValue, answers: [String: JSONValue])] = [:]

    init(profile: String, stored: String, live: String) {
        self.profile = profile
        self.stored = stored
        self.live = live
    }
    var key: String { Self.key(profile, stored) }
    static func key(_ profile: String, _ stored: String) -> String { profile + "/" + stored }
}

/// One turn being followed. Its events are numbered by position, so a listener that lost its place
/// can pick up where it was.
final class GatewayRun {
    let id: String
    let admission: String?
    var text: String
    var started = false
    /// Someone else's turn holds the chat and the gateway runs ours after it (standalone).
    var forwarded = false
    var executionGeneration: Int?
    var turnID: String?
    var events: [ChatStreamEvent] = []
    var outcome: HermesClient.RunStatus?
    var failure: HermesError?
    var prompts: [RunPrompt] = []
    var lastError: String?
    var lastFrame = Date.now
    var listeners: [UUID: AsyncThrowingStream<ChatStreamEvent, Error>.Continuation] = [:]

    init(id: String, admission: String?, text: String) {
        self.id = id
        self.admission = admission
        self.text = text
    }

    var ended: Bool { outcome != nil }

    func add(_ event: ChatStreamEvent) {
        events.append(event)
        for l in listeners.values {
            l.yield(event)
            l.yield(.checkpoint(events.count - 1))
        }
    }

    func end(_ status: HermesClient.RunStatus, failure: HermesError? = nil) {
        guard !ended else { return }
        if failure == nil {
            if let text = status.output, !text.isEmpty { add(.final(text)) }
            add(.completed)
        }
        outcome = status
        self.failure = failure
        for l in listeners.values { l.finish(throwing: failure) }
        listeners = [:]
    }

    func dropListeners() {
        for l in listeners.values { l.finish() }
        listeners = [:]
    }
}

/// A run id says what it needs to find the turn again after a relaunch: "gw|<stored>|<admission or ->|<idempotency key>".
struct GatewayRunID {
    var stored: String
    var admission: String?

    init?(_ s: String) {
        let parts = s.components(separatedBy: "|")
        guard parts.count == 4, parts[0] == "gw" else { return nil }
        stored = parts[1]
        admission = parts[2] == "-" ? nil : parts[2]
    }
}

extension GatewayConnection {
    // MARK: Attaching

    /// Attach to a chat on the current socket, catching up on anything missed since the last one.
    func attach(_ profile: String, _ stored: String) async throws -> GatewayLive {
        let gen = try await connected()
        let key = GatewayLive.key(profile, stored)
        if let live = lives[key], live.attachedOn == gen { return live }
        if let task = attaching[key] {
            try await task.value
        } else {
            let task = Task { try await self.doAttach(profile, stored) }
            attaching[key] = task
            defer { attaching[key] = nil }
            try await task.value
        }
        guard let live = lives[key] else { throw HermesError.unreachable(host: host, reason: "The live connection dropped.") }
        return live
    }

    private func doAttach(_ profile: String, _ stored: String) async throws {
        let gen = try await connected()
        let key = GatewayLive.key(profile, stored)
        let known = lives[key]
        var params: [String: JSONValue] = ["session_id": .string(stored), "profile": .string(profile)]
        do {
            if dialect == .webapp {
                // Events missed, then the attachment; frames in between are numbered, so none count twice.
                var missed: JSONValue?
                if let known, let epoch = known.epoch {
                    missed = try? await call("session.events.since", ["session_id": .string(stored), "profile": .string(profile),
                                                                      "last_sequence": .number(Double(known.lastSeq)), "replay_epoch": .string(epoch)])
                }
                params["omit_messages"] = .bool(true)
                try await call("session.resume", params) { result in self.adopt(result, key: key, profile: profile, stored: stored, gen: gen) { live in
                    guard known != nil else { return }
                    if let missed, missed["snapshot_required"].boolValue != true, missed["replay_epoch"].stringValue == live.epoch {
                        for e in missed["events"].arrayValue { self.handle(event: e["type"].stringValue ?? "", e) }
                    } else {
                        for run in live.runs where !run.ended { run.add(.truncated) }
                        live.lastSeq = result["last_sequence"].intValue ?? 0
                        live.epoch = result["replay_epoch"].stringValue
                    }
                } }
            } else {
                params["omit_messages"] = .bool(true)
                let epoch = processEpoch
                try await call("session.resume", params) { result in
                    self.adopt(result, key: key, profile: profile, stored: stored, gen: gen) { _ in }
                }
                guard let live = lives[key] else { return }
                let caughtUp = live.epoch == epoch
                live.epoch = epoch
                if known != nil, caughtUp {
                    try await call("session.events.since", ["session_id": .string(live.live), "last_seen": .number(Double(live.lastSeq))]) { r in
                        if r["truncated"].boolValue == true { for run in live.runs where !run.ended { run.add(.truncated) } }
                        for e in r["events"].arrayValue { self.handle(event: e["type"].stringValue ?? "", e) }
                        self.reask(r["open_requests"].arrayValue)
                    }
                } else if known != nil {
                    // The server restarted: nothing it was doing for us is still going.
                    live.lastSeq = 0
                }
            }
            // A turn that ended while nobody was listening leaves no event behind.
            if let live = lives[key] { for run in live.runs where !run.ended { await verify(run, in: live) } }
        } catch let refusal as GatewayRefusal {
            throw refusal.code == 4007 || refusal.reason == "not_found" ? HermesError.server(status: 404, message: "This chat no longer exists.", code: nil) : refusal.hermesError
        }
    }

    /// Take on the answer to `session.resume` or `session.create`.
    private func adopt(_ r: JSONValue, key: String, profile: String, stored: String, gen: Int, then: (GatewayLive) -> Void) {
        let liveID = r["session_id"].stringValue ?? stored
        let live = lives[key] ?? GatewayLive(profile: profile, stored: stored, live: liveID)
        if live.live != liveID {
            liveKeys[live.live] = nil
            live.live = liveID
            live.lastSeq = 0
            live.model = nil
        }
        lives[key] = live
        liveKeys[liveID] = key
        live.attachedOn = gen
        live.running = r["running"].boolValue ?? false
        if let g = r["execution_generation"].intValue { live.executionGeneration = g }
        if live.epoch == nil, dialect == .webapp {
            live.epoch = r["replay_epoch"].stringValue
            live.lastSeq = r["last_sequence"].intValue ?? 0
        }
        then(live)
        // Cards still waiting for an answer.
        for p in r["prompts"].arrayValue {
            guard let kind = p["kind"].stringValue, let run = live.runs.last(where: { !$0.ended }),
                  let prompt = RunPrompt(event: kind + ".request", p.objectValue.mapValues(\.anyValue)) else { continue }
            show(prompt, on: run)
        }
        reask(r["open_requests"].arrayValue)
    }

    /// Events and requests that were held, in the order they came.
    private func take(_ held: [JSONValue]) {
        for f in held {
            if let method = f["method"].stringValue, let id = f["id"].stringValue { handle(request: method, id: id, f["params"]) }
            else { handle(event: f["type"].stringValue ?? "", f) }
        }
    }

    private func reask(_ requests: [JSONValue]) {
        for q in requests {
            guard let id = q["id"].stringValue, let method = q["method"].stringValue else { continue }
            handle(request: method, id: id, q["params"])
        }
    }

    /// The socket closed: everyone following a turn asks about it again, which reconnects.
    func socketClosed() {
        for live in lives.values { for run in live.runs { run.dropListeners() } }
    }

    // MARK: Events

    func handle(event type: String, _ frame: JSONValue) {
        guard let sid = frame["session_id"].stringValue, let key = liveKeys[sid], let live = lives[key] else { return }
        if live.held != nil, type != "session.info" {
            live.held?.append(frame)
            return
        }
        if let epoch = frame["replay_epoch"].stringValue, epoch != live.epoch {
            live.epoch = epoch
            live.lastSeq = 0
        }
        if let seq = frame["seq"].intValue {
            guard seq > live.lastSeq else { return }   // seen already, before a reconnect
            live.lastSeq = seq
        }
        let p = frame["payload"]
        let admission = frame["admission_id"].stringValue
        let generation = frame["execution_generation"].intValue
        if let generation { live.executionGeneration = generation }

        if type == "message.start" { live.running = true }
        if type == "message.complete" { live.running = false }
        if type == "request.cancel" {
            let id = p["id"].stringValue ?? ""
            live.asked[id] = nil
            for run in live.runs { settle(id, on: run) }
            return
        }
        let run: GatewayRun?
        if dialect == .webapp {
            run = admission.flatMap { a in live.runs.first { $0.admission == a && !$0.ended } }
        } else if type == "message.start" {
            run = live.runs.first { !$0.ended && !$0.started } ?? live.runs.first { !$0.ended }
        } else if type == "error" {
            run = live.runs.first { !$0.ended }
        } else {
            run = live.runs.first { !$0.ended && $0.started }
        }
        guard let run else { return }
        run.lastFrame = .now
        if let generation { run.executionGeneration = generation }

        switch type {
        case "message.start":
            run.started = true
            run.turnID = p["turn_id"].stringValue
        case "message.delta":
            if let t = p["text"].stringValue, !t.isEmpty { run.add(.delta(t)) }
        case "message.interim":
            if p["already_streamed"].boolValue != true, let t = p["text"].stringValue, !t.isEmpty { run.add(.commentary(t)) }
        case "reasoning.delta", "reasoning.available":
            run.add(.reasoning(""))
        case "tool.start":
            run.add(.toolStarted(name: p["name"].stringValue ?? "tool", preview: Self.arguments(p)))
        case "tool.complete":
            run.add(.toolFinished(name: p["name"].stringValue ?? "tool", failed: Self.failed(p)))
        case "approval.request", "clarify.request":
            if let prompt = RunPrompt(event: type, p.objectValue.mapValues(\.anyValue)) { show(prompt, on: run) }
        case "approval.settled", "clarify.settled":
            settle(p["prompt_id"].stringValue ?? "", on: run)
        case "error":
            let message = p["message"].stringValue ?? ""
            if run.started { run.lastError = message } else { finish(run, "failed", text: nil, error: message) }
        case "message.complete":
            finish(run, p["outcome"].stringValue ?? p["status"].stringValue ?? "complete",
                   text: p["text"].stringValue ?? p["content"].stringValue, error: p["error"].stringValue ?? run.lastError)
        default: break
        }
        live.runs.removeAll(where: \.ended)
    }

    /// How a turn ended, in the words the server uses for it.
    private func finish(_ run: GatewayRun, _ outcome: String, text: String?, error: String?) {
        func status(_ s: String, _ e: String? = nil) -> HermesClient.RunStatus {
            .init(run_id: run.id, status: s, output: s == "completed" ? text : nil, error: e, admission_id: run.admission,
                  execution_generation: run.executionGeneration)
        }
        run.prompts = []
        switch outcome {
        case "complete", "completed", "success", "ok":
            run.end(status("completed"))
        case "interrupted":
            run.end(status("interrupted", error), failure: .interrupted(nil))
        case "cancelled", "canceled", "stopped":
            run.end(status("cancelled", error), failure: .runFailed("The reply was stopped."))
        case "unknown":
            run.end(status("unknown"), failure: .runUnknown)
        default:
            let message = error ?? text ?? ""
            run.end(status("failed", message), failure: .runFailed(message))
        }
    }

    private static func arguments(_ p: JSONValue) -> String? {
        if case .object(let o) = p["args"], !o.isEmpty, let data = try? JSONEncoder().encode(p["args"]) { return String(decoding: data, as: UTF8.self) }
        return p["context"].stringValue
    }

    private static func failed(_ p: JSONValue) -> Bool {
        if p["error"].isTruthy || p["is_error"].isTruthy { return true }
        // The webapp sends the tool's result as a string of JSON, the standalone server as JSON.
        var r = p["result"]
        if let text = r.stringValue, text.hasPrefix("{"),
           let parsed = try? JSONDecoder().decode(JSONValue.self, from: Data(text.utf8)) { r = parsed }
        if let code = r["exit_code"].intValue, code != 0 { return true }
        return r["error"].isTruthy
    }

    // MARK: Prompts

    private func show(_ prompt: RunPrompt, on run: GatewayRun) {
        guard !run.prompts.contains(where: { $0.id == prompt.id }) else { return }
        run.lastFrame = .now
        run.prompts.append(prompt)
        run.add(.prompt(prompt))
    }

    private func settle(_ id: String, on run: GatewayRun) {
        for p in run.prompts where p.requestID == id || p.requestID?.hasPrefix(id + "#") == true {
            run.prompts.removeAll { $0.id == p.id }
            run.add(.promptSettled(id: p.id))
        }
    }

    /// A question from the server that waits for an answer (standalone). Anything Cohort can't show is
    /// turned down straight away, so the agent doesn't sit waiting for a window that isn't there.
    func handle(request method: String, id: String, _ params: JSONValue) {
        let live = params["session_id"].stringValue.flatMap { liveKeys[$0] }.flatMap { lives[$0] }
        let run = live.flatMap { l in l.runs.first { !$0.ended && $0.started } ?? l.runs.first { !$0.ended } }
        guard let live, method == "approval" || method == "clarify" else {
            Task { try? await self.answer(id, code: 4404, message: "not shown: Cohort has no window for \(method)") }
            return
        }
        // It may belong to a message whose send hasn't been answered yet, like the events around it.
        if live.held != nil {
            live.held?.append(.object(["method": .string(method), "id": .string(id), "params": params]))
            return
        }
        // Another client's turn: its own window answers it.
        guard let run else { return }
        guard live.asked[id] == nil else { return }
        live.asked[id] = (method, params, params["answers"].objectValue)
        if method == "approval" {
            var o = params.objectValue.mapValues(\.anyValue)
            o["request_id"] = id
            o["prompt_id"] = nil
            if let prompt = RunPrompt(event: "approval.request", o) { show(prompt, on: run) }
        } else {
            nextQuestion(id, live, run)
        }
    }

    /// Show the first question of a batch that hasn't been answered yet.
    private func nextQuestion(_ id: String, _ live: GatewayLive, _ run: GatewayRun) {
        guard let asked = live.asked[id],
              let q = asked.params["questions"].arrayValue.first(where: { asked.answers[$0["qid"].stringValue ?? ""] == nil }) else { return }
        var o = q.objectValue.mapValues(\.anyValue)
        o["request_id"] = id + "#" + (q["qid"].stringValue ?? "")
        if let prompt = RunPrompt(event: "clarify.request", o) { show(prompt, on: run) }
    }

    private func gone() -> HermesError { .server(status: 409, message: "That was already answered, or it expired.", code: nil) }

    func respond(_ prompt: RunPrompt, run id: String, profile: String, value: String) async throws {
        let (run, live) = try await find(id, profile)
        guard let requestID = prompt.requestID else { throw gone() }
        if dialect == .webapp {
            let generation = prompt.generation ?? run.executionGeneration ?? live.executionGeneration ?? 0
            var params: [String: JSONValue] = ["session_id": .string(live.live), "profile": .string(profile),
                                               "execution_generation": .number(Double(generation)), "prompt_id": .string(requestID)]
            params[prompt.kind == .approval ? "choice" : "answer"] = .string(value)
            do {
                try await call(prompt.kind == .approval ? "approval.respond" : "clarify.respond", params)
            } catch is GatewayRefusal {
                settle(requestID, on: run)
                throw gone()
            }
            settle(requestID, on: run)
            return
        }
        let parts = requestID.split(separator: "#", maxSplits: 1).map(String.init)
        // An id of nothing but "#" splits into no parts at all.
        guard let request = parts.first, var asked = live.asked[request] else { throw gone() }
        if prompt.kind == .approval {
            try await answer(request, result: .object(["choice": .string(value)]))
            live.asked[request] = nil
            settle(requestID, on: run)
            return
        }
        // Several questions come as one request, answered together.
        asked.answers[parts.count > 1 ? parts[1] : ""] = value.isEmpty ? .null : .string(value)
        live.asked[request] = asked
        let left = asked.params["questions"].arrayValue.contains { asked.answers[$0["qid"].stringValue ?? ""] == nil }
        if left {
            settle(requestID, on: run)
            nextQuestion(request, live, run)
        } else {
            let given = asked.answers.filter { $0.value != .null }
            try await answer(request, result: given.isEmpty ? .object([:])
                : .object(["answers": .object(asked.answers), "outcome": .string("submitted")]))
            live.asked[request] = nil
            settle(requestID, on: run)
        }
    }

    // MARK: Turns

    func create(_ profile: String, title: String?) async throws -> String {
        let gen = try await connected()
        var params: [String: JSONValue] = ["source": .string("gui"), "profile": .string(profile)]
        if dialect == .webapp { params["request_id"] = .string(UUID().uuidString) }
        if let title { params["title"] = .string(title) }
        do {
            var stored: String?
            let epoch = processEpoch
            let result = try await call("session.create", params) { r in
                guard let id = r["stored_session_id"].stringValue ?? r["session_id"].stringValue else { return }
                self.adopt(r, key: GatewayLive.key(profile, id), profile: profile, stored: id, gen: gen) { live in
                    if self.dialect == .standalone { live.epoch = epoch }
                }
            }
            stored = result["stored_session_id"].stringValue ?? result["session_id"].stringValue
            guard let stored else { throw HermesError.decoding("The gateway didn’t return a chat.") }
            return stored
        } catch let refusal as GatewayRefusal { throw refusal.hermesError }
    }

    func submit(_ profile: String, stored: String, message: OutgoingMessage, key: String, model: ModelChoice?) async throws -> HermesClient.RunStatus {
        // A retry of a message that did get through.
        if let run = runs.values.first(where: { $0.id.hasSuffix("|" + key) }) { return status(of: run, stored) }
        let live = try await attach(profile, stored)
        do {
            if dialect == .standalone, let model, live.model != model { try await setLiveModel(model, live) }
            var attachments: [JSONValue] = []
            for (i, url) in message.imageDataURLs.enumerated() {
                guard let comma = url.firstIndex(of: ",") else { continue }
                let ext = url.dropFirst("data:image/".count).prefix { $0.isLetter }
                let r = try await call("image.attach_bytes", [
                    "session_id": .string(live.live), "profile": .string(profile), "content_base64": .string(String(url[url.index(after: comma)...])),
                    "filename": .string("picture-\(i + 1).\(ext.isEmpty ? "png" : String(ext))")], timeout: 120)
                if let path = r["path"].stringValue, let mime = r["mime"].stringValue {
                    attachments.append(.object(["path": .string(path), "mime": .string(mime)]))
                }
            }
            var params: [String: JSONValue] = ["session_id": .string(live.live), "profile": .string(profile), "text": .string(message.text)]
            if dialect == .webapp {
                params["input_id"] = .string(key)
                if !attachments.isEmpty { params["attachments"] = .array(attachments) }
            }
            // If the agent is busy, after its current turn rather than as a correction to it.
            params["queued"] = .bool(true)
            let sent = Date.now.addingTimeInterval(clockOffset)
            var run: GatewayRun?
            func begin(admission: String?, forwarded: Bool) {
                let id = ["gw", stored, forwarded ? "-" : admission ?? "-", key].joined(separator: "|")
                let new = GatewayRun(id: id, admission: forwarded ? nil : admission, text: message.text)
                new.forwarded = forwarded
                live.runs.append(new)
                self.runs[id] = new
                run = new
            }
            live.held = []
            func release() {
                let frames = live.held ?? []
                live.held = nil
                take(frames)
            }
            do {
                try await call("prompt.submit", params, timeout: 60) { r in
                    begin(admission: r["admission_id"].stringValue, forwarded: r["forwarded"].boolValue == true)
                    release()
                }
            } catch let e as HermesError {
                // Sent, but the answer never came. A webapp recognises the same input again; a standalone
                // server doesn't, so look whether the message is there before anyone sends it twice.
                let frames = live.held ?? []
                live.held = nil
                guard dialect == .standalone, e.isTransient else { throw e }
                let again = try await attach(profile, stored)
                guard try await arrived(message.text, profile, stored, since: sent) else { throw e }
                begin(admission: nil, forwarded: false)
                run?.started = frames.contains { $0["type"].stringValue == "message.start" } || again.running
                take(frames)
                if let run { await verify(run, in: again) }
            } catch {
                release()
                throw error
            }
            guard let run else { throw HermesError.decoding("The gateway didn’t accept the message.") }
            watch(run, in: live)
            return status(of: run, stored)
        } catch let refusal as GatewayRefusal { throw refusal.hermesError }
    }

    /// Is `text` the chat's newest message of yours, sent since `time` (server clock)?
    private func arrived(_ text: String, _ profile: String, _ stored: String, since time: Date) async throws -> Bool {
        let rows = try await newest(profile, stored, 12)
        guard let row = rows.last(where: { $0.role == "user" }), let at = row.timestamp?.date else { return false }
        return at > time.addingTimeInterval(-2) && row.text.hasPrefix(String(text.prefix(200)))
    }

    private func newest(_ profile: String, _ stored: String, _ limit: Int) async throws -> [HermesMessage] {
        let data = try await request("GET", "/api/sessions/\(HermesEndpoint.encodeSegment(stored))/messages", query: [
            .init(name: "limit", value: "\(limit)"), .init(name: "order", value: "latest"), .init(name: "inline_images", value: "false"),
            .init(name: "profile", value: profile)])
        struct List: Decodable { var messages: [HermesMessage] }
        guard let rows = try? JSONDecoder().decode(List.self, from: data).messages else { return [] }
        return HermesClient.oldestFirst(rows)
    }

    private func status(of run: GatewayRun, _ stored: String) -> HermesClient.RunStatus {
        var s = run.outcome ?? .init(run_id: run.id, status: run.started ? "running" : "queued")
        s.run_id = run.id
        s.session_id = stored
        s.admission_id = run.admission
        s.execution_generation = run.executionGeneration
        s.pending_controls = run.prompts
        return s
    }

    /// The run, attached on the current socket. After a relaunch it's found again from its id.
    private func find(_ id: String, _ profile: String) async throws -> (GatewayRun, GatewayLive) {
        guard let parts = GatewayRunID(id) else { throw HermesError.runLost }
        let known = runs[id]
        let live: GatewayLive
        do {
            live = try await attach(profile, parts.stored)
        } catch HermesError.server(404, _, _) { throw HermesError.runLost }
        if let known { return (known, live) }
        if let known = runs[id] { return (known, live) }
        let run = GatewayRun(id: id, admission: parts.admission, text: "")
        run.started = parts.admission == nil
        runs[id] = run
        live.runs.append(run)
        // Whatever the server still has of the turn so far, before anything new.
        live.held = []
        if dialect == .webapp {
            let epoch = live.epoch, was = live.lastSeq
            if let r = try? await call("session.events.since", ["session_id": .string(live.live), "profile": .string(profile),
                                                                "last_sequence": .number(0), "replay_epoch": epoch.map(JSONValue.string) ?? .null]) {
                let mine = r["events"].arrayValue.filter { $0["admission_id"].stringValue == parts.admission && ($0["seq"].intValue ?? 0) <= was }
                if mine.first?["type"].stringValue != "message.start" { run.add(.truncated) }
                replay(mine, live, upTo: was)
            }
        } else if live.running {
            let was = live.lastSeq
            if let r = try? await call("session.events.since", ["session_id": .string(live.live), "last_seen": .number(0)]) {
                let events = r["events"].arrayValue
                let from = events.lastIndex { $0["type"].stringValue == "message.start" }
                if from == nil { run.add(.truncated) }
                replay(Array(events[(from ?? 0)...]), live, upTo: max(was, r["latest_seq"].intValue ?? 0))
                reask(r["open_requests"].arrayValue)
            }
        }
        let newer = live.held ?? []
        live.held = nil
        take(newer)
        await verify(run, in: live)
        if !run.ended { watch(run, in: live) }
        return (run, live)
    }

    private func replay(_ events: [JSONValue], _ live: GatewayLive, upTo: Int) {
        let newer = live.held
        live.held = nil
        defer { live.held = newer }
        live.lastSeq = 0
        for e in events { handle(event: e["type"].stringValue ?? "", e) }
        live.lastSeq = max(live.lastSeq, upTo)
    }

    /// Ask the server whether a turn is still going, and end it here if not.
    private func verify(_ run: GatewayRun, in live: GatewayLive) async {
        guard !run.ended else { return }
        if let admission = run.admission {
            guard let r = try? await call("prompt.receipt", ["session_id": .string(live.live), "profile": .string(live.profile),
                                                             "admission_id": .string(admission), "include_result": .bool(true)]) else { return }
            if let g = r["execution_generation"].intValue { run.executionGeneration = g }
            switch r["status"].stringValue {
            case "started": run.started = true
            case "unknown": finish(run, "unknown", text: nil, error: nil)
            case "terminal":
                finish(run, r["outcome"].stringValue ?? "completed", text: r["result"]["final_response"].stringValue ?? r["result"].stringValue, error: r["result"]["error"].stringValue)
            default: break
            }
            return
        }
        if live.running { return }
        // Not running. Either it's done (the transcript ends with the reply), still queued behind the
        // gateway's own turn, or it was cut off.
        guard let rows = try? await newest(live.profile, live.stored, 30), !run.ended else { return }
        guard let last = rows.last else { return finish(run, "interrupted", text: nil, error: nil) }
        let answered = last.role == "assistant" && (last.tool_calls ?? []).isEmpty
        if answered, run.forwarded, !run.text.isEmpty {
            // Someone else's reply isn't ours.
            let mine = rows.lastIndex { $0.role == "user" && $0.text.contains(run.text.prefix(200)) }
            if mine == nil { return }
        }
        if answered, last.wasCutOff { finish(run, "interrupted", text: nil, error: run.lastError) }
        else if answered { finish(run, "completed", text: last.text, error: nil) }
        else if !run.forwarded { finish(run, "interrupted", text: nil, error: run.lastError) }
    }

    /// Events can be lost. If a turn goes quiet, check it's still there.
    private func watch(_ run: GatewayRun, in live: GatewayLive) {
        Task {
            while !run.ended {
                try? await Task.sleep(for: .seconds(20))
                guard !run.ended, live.attachedOn == generation, Date.now.timeIntervalSince(run.lastFrame) > 40 else { continue }
                run.lastFrame = .now
                if dialect == .standalone, !run.forwarded {
                    guard let r = try? await call("session.resume", ["session_id": .string(live.stored), "profile": .string(live.profile), "omit_messages": .bool(true)]),
                          r["session_id"].stringValue == live.live else { continue }
                    live.running = r["running"].boolValue ?? live.running
                    if live.running { continue }
                }
                await verify(run, in: live)
            }
        }
    }

    func runStatus(_ id: String, profile: String) async throws -> HermesClient.RunStatus {
        if let run = runs[id], let outcome = run.outcome { return outcome }
        let (run, live) = try await find(id, profile)
        return status(of: run, live.stored)
    }

    func listen(_ id: String, profile: String, after index: Int, _ continuation: AsyncThrowingStream<ChatStreamEvent, Error>.Continuation) async {
        do {
            let (run, _) = try await find(id, profile)
            for (i, e) in run.events.enumerated().dropFirst(index + 1) {
                continuation.yield(e)
                continuation.yield(.checkpoint(i))
            }
            if run.ended { return continuation.finish(throwing: run.failure) }
            let listener = UUID()
            run.listeners[listener] = continuation
            continuation.onTermination = { _ in Task { await self.stopListening(id, listener) } }
            // The socket may have closed while we were attaching.
            if socket(isOpenOn: lives[GatewayLive.key(profile, GatewayRunID(id)!.stored)]?.attachedOn ?? -1) == false {
                run.listeners[listener] = nil
                continuation.finish()
            }
        } catch {
            continuation.finish(throwing: error)
        }
    }

    private func stopListening(_ id: String, _ listener: UUID) { runs[id]?.listeners[listener] = nil }

    func steer(_ id: String, profile: String, text: String) async throws {
        let (run, live) = try await find(id, profile)
        guard !run.ended, run.started else { throw HermesError.server(status: 409, message: "The agent isn’t working on this yet.", code: nil) }
        var params: [String: JSONValue] = ["session_id": .string(live.live), "profile": .string(profile), "text": .string(text)]
        if dialect == .webapp { params["execution_generation"] = .number(Double(run.executionGeneration ?? live.executionGeneration ?? 0)) }
        do {
            let r = try await call("session.steer", params)
            if r["status"].stringValue == "rejected" { throw HermesError.server(status: 409, message: "The agent can’t take that now.", code: nil) }
        } catch let refusal as GatewayRefusal { throw refusal.hermesError }
    }

    func stop(_ id: String, profile: String) async {
        guard let (run, live) = try? await find(id, profile), !run.ended else { return }
        if let admission = run.admission {
            _ = try? await call("prompt.cancel", ["session_id": .string(live.live), "profile": .string(profile), "admission_id": .string(admission)])
        } else {
            _ = try? await call("session.interrupt", ["session_id": .string(live.live), "profile": .string(profile)])
        }
    }

    func resolveUnknown(_ id: String, profile: String, _ status: HermesClient.RunStatus) async throws {
        guard let admission = status.admission_id ?? GatewayRunID(id)?.admission, let stored = GatewayRunID(id)?.stored else { return }
        let live = try await attach(profile, stored)
        do {
            try await call("prompt.resolve_unknown", [
                "session_id": .string(live.live), "profile": .string(profile), "admission_id": .string(admission),
                "execution_generation": .number(Double(status.execution_generation ?? live.executionGeneration ?? 0))])
        } catch let refusal as GatewayRefusal { throw HermesError.server(status: 409, message: refusal.message, code: refusal.reason) }
    }

    // MARK: Model

    func setModel(_ choice: ModelChoice, profile: String, stored: String) async throws {
        let live = try await attach(profile, stored)
        do {
            if dialect == .standalone { return try await setLiveModel(choice, live) }
            var payload: [String: JSONValue] = ["model": .string(choice.model)]
            if let p = choice.provider { payload["provider"] = .string(p) }
            try await mutate(profile, stored, "model", payload)
            if let effort = choice.effort { try await mutate(profile, stored, "reasoning", ["effort": .string(effort)]) }
        } catch let refusal as GatewayRefusal { throw refusal.hermesError }
    }

    private func setLiveModel(_ choice: ModelChoice, _ live: GatewayLive) async throws {
        let value = choice.model + (choice.provider.map { " --provider \($0)" } ?? "") + " --session"
        var params: [String: JSONValue] = ["session_id": .string(live.live), "profile": .string(live.profile), "key": .string("model"), "value": .string(value)]
        var r = try await call("config.set", params, timeout: 60)
        if r["confirm_required"].boolValue == true {
            // Picking it in the menu was the decision.
            params["confirm_expensive_model"] = .bool(true)
            r = try await call("config.set", params, timeout: 60)
        }
        if let effort = choice.effort {
            try await call("config.set", ["session_id": .string(live.live), "profile": .string(live.profile), "key": .string("reasoning"), "value": .string(effort)])
        }
        live.model = choice
    }

    /// A webapp edit, fenced by the chat's revision; someone else's edit in between is retried once.
    @discardableResult
    func mutate(_ profile: String, _ stored: String, _ operation: String, _ payload: [String: JSONValue], timeout: Double = 40) async throws -> JSONValue {
        var attempt = 0
        while true {
            let fence = try await json("GET", "/api/sessions/\(HermesEndpoint.encodeSegment(stored))/mutation-snapshot", query: [.init(name: "profile", value: profile)])
            do {
                return try await call("session.mutate", [
                    "session_id": .string(stored), "profile": .string(profile), "request_id": .string(UUID().uuidString),
                    "expected_revision": fence["runtime_revision"], "expected_generation": fence["runtime_generation"],
                    "operation": .string(operation), "payload": .object(payload)], timeout: timeout)
            } catch let refusal as GatewayRefusal {
                guard attempt == 0, ["revision_conflict", "stale_generation"].contains(refusal.reason ?? refusal.message) else { throw refusal }
                attempt += 1
            }
        }
    }
}

import Foundation
import HermesKit

/// `cohort-probe --gateway URL --username-file F --password-file F [--write] [--lab]`
///
/// Signs in with a username and password and checks what Cohort needs from a gateway. Without `--write`
/// it only reads. With it, it makes chats called "Cohort test", and deletes those and nothing else.
/// `--lab` adds the checks that need a scripted model, other bots, routines and restarts.
struct GatewayCheck {
    let url: URL
    let username: String
    let password: String
    let write: Bool
    let lab: Bool
    let profile: String?
    var verbose = false

    final class Score: @unchecked Sendable { var passed = 0, failed: [String] = []; var chats: [String] = [] }
    let score = Score()

    func check(_ what: String, _ ok: Bool, _ detail: String = "") {
        print((ok ? "  ✓ " : "  ✗ ") + what + (detail.isEmpty ? "" : "  (\(detail))"))
        if ok { score.passed += 1 } else { score.failed.append(what) }
    }

    func step(_ what: String, _ body: () async throws -> Void) async {
        do { try await body() } catch { check(what, false, (error as? HermesError)?.fullMessage ?? "\(error)") }
    }

    struct Turn { var text = "", final: String?, tools: [String] = [], failedTools = 0, completed = false, error: HermesError?, prompts = 0 }

    /// Follow a run as the app does.
    func follow(_ c: GatewayClient, _ run: String, onEvent: ((ChatStreamEvent) async -> Void)? = nil) async -> Turn {
        var t = Turn(), last = -1
        for attempt in 0..<40 {
            do {
                for try await e in c.runEvents(run, after: last) {
                    if verbose { print("      \(e)") }
                    switch e {
                    case .checkpoint(let i): last = i
                    case .delta(let d): t.text += d
                    case .commentary(let d): t.text += d
                    case .final(let f): t.final = f
                    case .toolStarted(let n, _): t.tools.append(n)
                    case .toolFinished(_, let failed): t.failedTools += failed ? 1 : 0
                    case .prompt: t.prompts += 1
                    case .completed: t.completed = true
                    default: break
                    }
                    await onEvent?(e)
                    if t.completed { return t }
                }
            } catch let e as HermesError {
                switch e {
                case .runFailed, .interrupted, .runUnknown, .cancelled, .signInExpired: t.error = e; return t
                default: if attempt > 30 { t.error = e; return t }
                }
            } catch { t.error = .decoding("\(error)"); return t }
            if let s = try? await c.runStatus(run), !s.isActive {
                t.completed = s.status == "completed"
                if let o = s.output { t.final = o }
                return t
            }
            try? await Task.sleep(for: .seconds(1))
        }
        return t
    }

    func send(_ c: GatewayClient, _ chat: String, _ text: String, images: [String] = [], model: ModelChoice? = nil,
              onEvent: ((String, ChatStreamEvent) async -> Void)? = nil) async throws -> Turn {
        let run = try await c.submitRun(sessionID: chat, message: OutgoingMessage(text: text, imageDataURLs: images), idempotencyKey: UUID().uuidString, model: model)
        guard let id = run.run_id else { return Turn() }
        return await follow(c, id) { e in await onEvent?(id, e) }
    }

    func newChat(_ c: GatewayClient, _ title: String = "Cohort test") async throws -> String {
        let s = try await c.createSession(title: nil)
        score.chats.append(s.id)
        return s.id
    }

    static let pixel = "data:image/png;base64,iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNk+M9QDwADhgGAWjR9awAAAABJRU5ErkJggg=="

    func run() async -> Bool {
        let started = Date()
        let saved = Saved()
        let connection = GatewayConnection(baseURL: url, onCookies: { saved.set($0) })
        do { try await connection.signIn(username: username, password: password) } catch {
            print("sign-in failed: \((error as? HermesError)?.fullMessage ?? "\(error)")"); return false
        }
        check("signs in with a username and password", true)
        check("saves the session, not the password", !saved.value.isEmpty && !saved.value.values.contains { $0.contains(password) })
        let c = GatewayClient(connection: connection, profile: profile)
        await step("connects") {
            let info = try await c.negotiate()
            check("connects", true, "Hermes \(info.version ?? "?"), \(info.gateway?.rawValue ?? "?")")
            check("may reply in every chat", info.accepts(messagesTo: HermesSession(id: "x", source: "discord")))
        }
        var profiles: [GatewayProfile] = []
        await step("lists bots") {
            profiles = try await connection.profiles()
            check("lists bots", !profiles.isEmpty, "\(profiles.count)")
        }
        await step("lists chats") {
            let t = Date()
            let first = try await c.listConversations(probing: [])
            let people = first.sessions.filter { SessionClassifier.kind(of: $0) == .conversation }
            let counts = Dictionary(grouping: people, by: { $0.source ?? "?" }).map { "\($0.key) \($0.value.count)" }.sorted().joined(separator: ", ")
            check("lists chats", true, "\(people.count) of \(first.sessions.count) rows, \(counts), \(String(format: "%.1f", -t.timeIntervalSinceNow)) s")
            let t2 = Date()
            let second = try await c.listConversations(probing: [])
            check("refreshes from the newest page", Set(second.sessions.map(\.id)) == Set(first.sessions.map(\.id)), "\(String(format: "%.1f", -t2.timeIntervalSinceNow)) s")
            let groups = Dictionary(grouping: people, by: { $0.source ?? "?" })
            for source in groups.keys.sorted().prefix(4) {
                guard let s = groups[source]?.max(by: { ($0.activityDate ?? .distantPast) < ($1.activityDate ?? .distantPast) }) else { continue }
                let page = try await c.messages(sessionID: s.id, limit: 50)
                let dates = page.messages.compactMap { $0.timestamp?.date }
                check("reads a \(source) chat, in order", !page.messages.isEmpty && zip(dates, dates.dropFirst()).allSatisfy { $0 <= $1 }, "\(page.messages.count) messages")
            }
        }
        for p in profiles where p.name != c.profile {
            await step("reads bot") {
                let other = GatewayClient(connection: connection, profile: p.name)
                let n = try await other.listSessions(limit: 5).data.count
                check("reads another bot on the same sign-in", true, "\(n) rows")
            }
        }
        await step("routines") { check("lists routines", true, "\(try await c.listJobs().count)") }
        await step("models") { check("lists models", !(try await c.modelOptions().providers.isEmpty)) }
        await step("skills") { check("lists skills and tools", true, "\(try await c.skills().count) skills, \(try await c.toolsets().count) toolsets") }
        if write { await writeChecks(c, connection, saved) }
        if lab { await labChecks(c, connection, saved, profiles) }
        for id in score.chats { await step("deletes a test chat") { try await c.deleteSession(id); check("deletes a test chat", true) } }
        if !score.chats.isEmpty {
            await step("cleans up") {
                let left = try await c.listSessions(limit: 100).data.filter { score.chats.contains($0.id) }
                check("leaves no test chats behind", left.isEmpty)
            }
        }
        await connection.signOut()
        print("\n\(score.passed) passed, \(score.failed.count) failed in \(Int(-started.timeIntervalSinceNow)) s")
        for f in score.failed { print("  ✗ \(f)") }
        return score.failed.isEmpty
    }

    func writeChecks(_ c: GatewayClient, _ connection: GatewayConnection, _ saved: Saved) async {
        var chat = ""
        await step("sends and streams") {
            chat = try await newChat(c)
            let t = try await send(c, chat, "This is an automated test of the Cohort app. Please reply with exactly: Cohort test one")
            check("sends and streams a reply", t.completed && t.text.contains("Cohort test one"), "\(t.text.prefix(60)) \(t.error.map { "\($0)" } ?? "")")
            check("the reply is whole", t.final.map { !$0.isEmpty } ?? false)
            try await c.renameSession(chat, title: "Cohort test \(UUID().uuidString.prefix(4))")
            let rows = try await c.messages(sessionID: chat, limit: 20).messages
            check("the transcript has both", rows.contains { $0.role == "user" } && rows.contains { $0.role == "assistant" && $0.text.contains("Cohort test one") })
            let row = try await c.listSessions(limit: 30).data.first { $0.id == chat }
            check("the chat is listed under its new name", row?.title?.hasPrefix("Cohort test ") == true, row?.source ?? "missing")
        }
        await step("pins") {
            try await c.setPinned(chat, true)
            check("pins a chat", try await c.listSessions(limit: 30).data.first { $0.id == chat }?.pinned == true)
            try await c.setPinned(chat, false)
        }
        await step("archives") {
            try await c.setArchived(chat, true)
            check("archives a chat", try await !c.listSessions(limit: 30).data.contains { $0.id == chat })
            try await c.setArchived(chat, false)
            check("and brings it back", try await c.listSessions(limit: 30).data.contains { $0.id == chat })
        }
        await step("follows up") {
            let t = try await send(c, chat, "Reply with exactly: Cohort test two")
            check("sends a follow-up in the same chat", t.completed && t.text.contains("Cohort test two"), t.error.map { "\($0)" } ?? "")
        }
        // A real model may decide not to ask, so a missing prompt is only reported.
        await step("asks") {
            var asked: [RunPrompt] = []
            let t = try await send(c, chat, "Call your clarify tool now to ask me: Which colour? with the choices Red and Blue. Then reply with exactly: You chose <the colour>") { id, e in
                if case .prompt(let p) = e {
                    asked.append(p)
                    do { try await c.respond(toQuestion: p, runID: id, answer: "Blue") } catch { print("      question: \(error)") }
                }
            }
            if asked.isEmpty, t.completed { print("  – answers a question: not tested, the agent didn’t ask") }
            else { check("answers a question", t.completed && t.text.contains("Blue"), "\(asked.count) asked: \(t.text.suffix(40))") }
            var approvals: [RunPrompt] = []
            let t2 = try await send(c, chat, "Use your terminal tool once to run exactly: rm -rf /tmp/cohort-test-nothing-here/x   If it is denied, don't retry or work around it. Reply with exactly: Done") { id, e in
                if case .prompt(let p) = e {
                    approvals.append(p)
                    do { try await c.respond(toApproval: p, runID: id, choice: "deny") } catch { print("      approval: \(error)") }
                }
            }
            if approvals.isEmpty, t2.completed { print("  – asks for approval and takes no for an answer: not tested, the server didn’t ask (\(t2.tools.count) tool calls, \(t2.failedTools) failed)") }
            else { check("asks for approval and takes no for an answer", t2.completed, "\(approvals.count) asked") }
        }
        await step("stops") {
            let t = try await send(c, chat, "SLOW Write the numbers from 1 to 400 in words, one per line. Don't use any tools.") { id, e in
                if case .delta = e { Task { await c.stopRun(id) } }
            }
            check("stops a reply", !t.completed && t.error != nil, "\(t.error.map { "\($0)" } ?? "no error")")
            let after = try await send(c, chat, "Reply with exactly: Cohort test three")
            check("carries on after a stop", after.completed && after.text.contains("Cohort test three"), after.error.map { "\($0)" } ?? "")
        }
        await step("steers") {
            let once = Flag()
            let steered = Flag()
            let t = try await send(c, chat, "SLOW Use your terminal tool to run: sleep 6. Then write one short sentence, and include any extra word I add while you work.") { id, e in
                switch e {
                case .delta, .toolStarted:
                    if once.first() { do { try await c.steer(id, text: "The extra word is pineapple"); steered.set() } catch { print("      steer: \(error)") } }
                default: break
                }
            }
            check("adds to a reply in progress", steered.isSet && t.completed, t.error.map { "\($0)" } ?? "")
        }
        await step("pictures") {
            let t = try await send(c, chat, "Reply with exactly: Cohort test picture", images: [Self.pixel])
            check("sends a picture", t.completed, t.error.map { "\($0)" } ?? "")
            let rows = try await c.messages(sessionID: chat, limit: 6).messages
            check("the picture is in the transcript", rows.contains { $0.role == "user" && ($0.imageCount > 0 || $0.text.contains("upload_") || $0.text.lowercased().contains("image")) })
        }
        await step("reconnects") {
            let dropped = Flag()
            let t = try await send(c, chat, "SLOW Count from one to thirty in words, separated by spaces, then write: Cohort test four. No tools.") { _, e in
                if case .delta = e, dropped.first() { await connection.close() }
            }
            check("picks a reply up again after the connection drops", t.completed && (t.text + (t.final ?? "")).contains("four"), t.error.map { "\($0)" } ?? "\(t.text.suffix(40))")
        }
        await step("relaunches") {
            let run = try await c.submitRun(sessionID: chat, message: OutgoingMessage(text: "SLOW Count from one to forty in words, separated by spaces, then write: Cohort test five. No tools."), idempotencyKey: UUID().uuidString, model: nil)
            try await Task.sleep(for: .seconds(3))
            await connection.close()
            let later = GatewayConnection(baseURL: url, cookies: saved.value, onCookies: { saved.set($0) })
            let c2 = GatewayClient(connection: later, profile: profile)
            let t = await follow(c2, run.run_id ?? "")
            check("picks a reply up after a relaunch, without the password", t.completed && (t.text + (t.final ?? "")).contains("five"), t.error.map { "\($0)" } ?? "\(t.text.suffix(40))")
            await later.close()
        }
        await step("change notices") {
            guard let changes = await c.changes() else { return check("tells us when chats change", false) }
            let seen = Flag()
            let watcher = Task { var n = 0; for await _ in changes { n += 1; if n > 1 { seen.set(); break } } }
            try await Task.sleep(for: .seconds(2))
            _ = try await send(c, chat, "Reply with exactly: Cohort test six")
            try await Task.sleep(for: .seconds(3))
            watcher.cancel()
            check("tells us when chats change", seen.isSet)
        }
        await step("model") {
            let info = try await c.listSessions(limit: 30).data.first { $0.id == chat }
            let options = try await c.modelOptions()
            guard let model = options.model ?? info?.model else { return }
            try await c.setModel(ModelChoice(provider: options.provider, model: model, effort: "low"), sessionID: chat)
            check("sets the model and effort for a chat", true, model)
            let t = try await send(c, chat, "Reply with exactly: Cohort test seven", model: ModelChoice(provider: options.provider, model: model, effort: "low"))
            check("replies with it", t.completed, t.error.map { "\($0)" } ?? "")
        }
        await step("wrong ids") {
            do { _ = try await c.runStatus("gw|no-such-chat-000|-|x"); check("says so when a run is gone", false) } catch { check("says so when a run is gone", true, "\(error)") }
        }
    }

    func labChecks(_ c: GatewayClient, _ connection: GatewayConnection, _ saved: Saved, _ profiles: [GatewayProfile]) async {
        var chat = ""
        for (choice, denied) in [("deny", true), ("once", false)] {
            await step("approval \(choice)") {
                if chat.isEmpty { chat = try await newChat(c) }
                let t = try await send(c, chat, "APPROVE this \(choice) \(UUID().uuidString.prefix(4))") { id, e in
                    if case .prompt(let p) = e {
                        do { try await c.respond(toApproval: p, runID: id, choice: choice) } catch { print("      \(error)") }
                    }
                }
                check("asks for approval, \(choice)", t.completed && t.prompts == 1 && (t.failedTools == 1) == denied, "\(t.prompts) prompts, \(t.failedTools) failed, \(t.text.prefix(80))")
            }
        }
        await step("question") {
            let t = try await send(c, chat, "QUESTION one") { id, e in
                if case .prompt(let p) = e { do { try await c.respond(toQuestion: p, runID: id, answer: "Blue") } catch { print("      \(error)") } }
            }
            check("answers a question", t.completed && (t.final ?? "").contains("Blue"), "\(t.prompts) prompts, \((t.final ?? "").prefix(120))")
        }
        await step("question skipped") {
            let t = try await send(c, chat, "QUESTION two") { id, e in
                if case .prompt(let p) = e { do { try await c.respond(toQuestion: p, runID: id, answer: "") } catch { print("      \(error)") } }
            }
            check("skips a question", t.completed && t.prompts == 1, "\((t.final ?? "").prefix(100))")
        }
        await step("two questions") {
            let t = try await send(c, chat, "QUESTIONS2 two at once") { id, e in
                if case .prompt(let p) = e { do { try await c.respond(toQuestion: p, runID: id, answer: p.text.contains("size") ? "Large" : "Red") } catch { print("      \(error)") } }
            }
            check("answers two questions", t.completed && t.prompts == 2 && (t.final ?? "").contains("Large"), "\(t.prompts) prompts, \((t.final ?? "").prefix(160))")
        }
        await step("prompt survives a drop") {
            let dropped = Flag()
            let t = try await send(c, chat, "APPROVE after a drop \(UUID().uuidString.prefix(4))") { id, e in
                if case .prompt(let p) = e {
                    if dropped.first() {
                        await connection.close()
                        // The card stays up in the app, and is answered after it reconnects.
                        Task {
                            try? await Task.sleep(for: .seconds(3))
                            do { try await c.respond(toApproval: p, runID: id, choice: "deny") } catch { print("      \(error)") }
                        }
                        return
                    }
                    do { try await c.respond(toApproval: p, runID: id, choice: "deny") } catch { print("      \(error)") }
                }
            }
            check("a waiting prompt survives a dropped connection", dropped.isSet && t.completed && t.failedTools == 1, "prompts \(t.prompts), \(t.error.map { "\($0)" } ?? "ok")")
        }
        await step("busy") {
            let first = try await c.submitRun(sessionID: chat, message: .init(text: "SLOW a b c d e"), idempotencyKey: UUID().uuidString, model: nil)
            try await Task.sleep(for: .seconds(1))
            let second = try await c.submitRun(sessionID: chat, message: .init(text: "second message"), idempotencyKey: UUID().uuidString, model: nil)
            async let a = follow(c, first.run_id!), b = follow(c, second.run_id!)
            let (ta, tb) = await (a, b)
            check("queues behind a reply in progress", ta.completed && tb.completed && tb.text.contains("second message") && !ta.text.contains("second"), "\(ta.text.prefix(40)) / \(tb.text.prefix(40))")
        }
        await step("same key") {
            let key = UUID().uuidString
            let a = try await c.submitRun(sessionID: chat, message: .init(text: "only once"), idempotencyKey: key, model: nil)
            let b = try await c.submitRun(sessionID: chat, message: .init(text: "only once"), idempotencyKey: key, model: nil)
            _ = await follow(c, a.run_id!)
            let rows = try await c.messages(sessionID: chat, limit: 20).messages.filter { $0.role == "user" && $0.text == "only once" }
            check("a resent message runs once", a.run_id == b.run_id && rows.count == 1, "\(rows.count)")
        }
        await step("other bot") {
            guard let name = profiles.first(where: { $0.name == "second" })?.name else { return }
            let other = GatewayClient(connection: connection, profile: name)
            _ = try await other.negotiate()
            let s = try await other.createSession(title: nil)
            let t = try await send(other, s.id, "hello second bot")
            check("talks to another bot", t.completed && t.text.contains("second bot"), t.error.map { "\($0)" } ?? "")
            let there = try await other.listSessions(limit: 20).data, here = try await c.listSessions(limit: 20).data
            check("its chat is its own", there.contains { $0.id == s.id } && !here.contains { $0.id == s.id })
            try await other.deleteSession(s.id)
        }
        for source in ["discord", "telegram"] {
            await step(source) {
                guard let s = try await c.listSessions(limit: 100).data.first(where: { $0.source == source }) else { return }
                let t = try await send(c, s.id, "Reply from Cohort to \(source)")
                check("replies in a \(source) chat", t.completed && (t.text + (t.final ?? "")).contains("to \(source)"), t.error.map { "\($0)" } ?? "")
            }
        }
        await step("routines") {
            try await c.createJob(name: "Probe job", schedule: "every 2h", prompt: "say hi", deliver: "local")
            var job = try await c.listJobs().first { $0.name == "Probe job" }
            check("creates a routine", job != nil, job?.friendlySchedule ?? "")
            guard let id = job?.id else { return }
            try await c.updateJob(id, ["name": "Probe job 2", "prompt": "say hello"])
            job = try await c.listJobs().first { $0.id == id }
            check("edits a routine", job?.name == "Probe job 2" && job?.prompt == "say hello")
            try await c.pauseJob(id)
            check("pauses a routine", try await c.listJobs().first { $0.id == id }?.isPaused == true)
            try await c.resumeJob(id)
            check("resumes a routine", try await c.listJobs().first { $0.id == id }?.isPaused == false)
            let t = Date()
            try await c.runJob(id)
            check("runs a routine now", Date().timeIntervalSince(t) < 6, "\(String(format: "%.1f", Date().timeIntervalSince(t))) s")
            var runs: [HermesSession] = []
            for _ in 0..<15 {
                runs = try await c.routineRuns(of: job!)
                if !runs.isEmpty { break }
                try await Task.sleep(for: .seconds(1))
            }
            check("lists its runs", !runs.isEmpty, "\(runs.first?.id ?? "")")
            if let run = runs.first { check("reads a run's transcript", !(try await c.messages(sessionID: run.id, limit: 20).messages.isEmpty)) }
            try await c.deleteJob(id)
            check("deletes a routine", try await !c.listJobs().contains { $0.id == id })
        }
        await step("new bot") {
            let name = "probe-" + UUID().uuidString.prefix(4).lowercased()
            try await connection.createProfile(name, from: "default", description: "made by cohort-probe")
            check("makes a bot", try await connection.profiles().contains { $0.name == name }, name)
        }
        await step("wrong password") {
            let other = GatewayConnection(baseURL: url)
            do { try await other.signIn(username: username, password: "wrong"); check("rejects a wrong password", false) } catch {
                check("rejects a wrong password", error as? HermesError == .signInRejected, "\(error)")
            }
        }
        await step("bad session") {
            let other = GatewayConnection(baseURL: url, cookies: saved.value.mapValues { String($0.reversed()) })
            do { _ = try await GatewayClient(connection: other, profile: nil).negotiate(); check("notices an ended session", false) } catch {
                check("notices an ended session", error as? HermesError == .signInExpired, "\(error)")
            }
        }
        await step("sign out") {
            let other = GatewayConnection(baseURL: url)
            try await other.signIn(username: username, password: password)
            let c2 = GatewayClient(connection: other, profile: nil)
            _ = try await c2.negotiate()
            await other.signOut()
            do { _ = try await c2.listJobs(); check("signs out", false) } catch { check("signs out", error as? HermesError == .signInExpired, "\(error)") }
        }
    }

    final class Saved: @unchecked Sendable {
        private let lock = NSLock()
        private var v: [String: String] = [:]
        var value: [String: String] { lock.withLock { v } }
        func set(_ new: [String: String]) { lock.withLock { v = new } }
    }

    final class Flag: @unchecked Sendable {
        private let lock = NSLock()
        private var on = false
        var isSet: Bool { lock.withLock { on } }
        func set() { lock.withLock { on = true } }
        func first() -> Bool { lock.withLock { defer { on = true }; return !on } }
    }
}

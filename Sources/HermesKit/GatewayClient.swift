import Foundation

/// One bot on a gateway Cohort is signed in to.
public final class GatewayClient: HermesTransport {
    public let connection: GatewayConnection
    public let profile: String
    private let cache = SessionCache()

    public init(connection: GatewayConnection, profile: String?) {
        self.connection = connection
        self.profile = profile ?? ProfileDiscovery.defaultProfile
    }

    private func query(_ items: [String: String] = [:]) -> [URLQueryItem] {
        (items.merging(["profile": profile]) { a, _ in a }).sorted { $0.key < $1.key }.map { URLQueryItem(name: $0.key, value: $0.value) }
    }

    private func path(_ id: String) -> String { "/api/sessions/" + HermesEndpoint.encodeSegment(id) }
    private func job(_ id: String, _ action: String = "") -> String { "/api/cron/jobs/" + HermesEndpoint.encodeSegment(id) + action }

    private func decode<T: Decodable>(_ type: T.Type, _ data: Data) throws -> T {
        do { return try JSONDecoder().decode(type, from: data) } catch {
            if HermesClient.looksLikeHTML(data) { throw HermesError.notHermes(detail: "It answered with a web page instead of JSON.") }
            throw HermesError.decoding("\(type): \(HermesClient.describe(error))")
        }
    }

    // MARK: Connecting

    public func negotiate() async throws -> ServerInfo {
        do {
            try await connection.connected()
            let served = try await connection.servedProfiles()
            guard let mine = served.profiles.first(where: { $0.name == profile }) else { throw HermesError.profileNotFound(profile) }
            let dialect = await connection.dialect ?? .standalone
            return ServerInfo(
                version: served.version, agentModelName: mine.displayName ?? (profile == "default" ? "hermes-agent" : profile),
                tier: .full, canListJobs: true,
                features: ["run_submission": true, "run_events_sse": true, "run_steer": true, "model_options": true, "skills_api": true,
                           "run_unknown_resolution": dialect == .webapp],
                gateway: dialect)
        } catch let refusal as GatewayRefusal { throw refusal.hermesError }
    }

    public func changes() async -> AsyncStream<Void>? { await connection.changes() }

    // MARK: Chats

    private struct Page: Decodable { var sessions: [HermesSession]; var total: Int? }

    private func page(limit: Int, offset: Int, extra: [String: String]) async throws -> Page {
        var items = ["limit": "\(min(100, limit))", "offset": "\(offset)", "order": "recent"]
        items.merge(extra) { a, _ in a }
        var p = try decode(Page.self, try await connection.request("GET", "/api/sessions", query: query(items)))
        // Pinned chats are listed even after they're archived.
        p.sessions.removeAll { $0.archived == true }
        return p
    }

    private static let automated = SessionClassifier.automatedSources.sorted().joined(separator: ",")

    public func listSessions(limit: Int, offset: Int, source: String?, title: String?) async throws -> HermesSessionList {
        let p = try await page(limit: limit, offset: offset, extra: source.map { ["source": $0] } ?? ["exclude_sources": Self.automated])
        return HermesSessionList(data: p.sessions, has_more: offset + p.sessions.count < (p.total ?? 0))
    }

    /// The first time, every chat; after that the newest page, with a full read every ten minutes.
    public func listConversations(probing sources: Set<String>, perSource: Int) async throws
        -> (sessions: [HermesSession], activeSources: Set<String>, failedSources: Set<String>) {
        let started = Date.now
        let first = try await page(limit: 100, offset: 0, extra: ["exclude_sources": Self.automated])
        var rows = first.sessions
        // Archived rows are dropped from the count too, so a page is full if the server has more.
        let more = first.total.map { $0 > 100 } ?? (rows.count >= 100)
        if let older = await cache.rows(notOlderThan: 600) {
            // Pinned chats join the first page however old they are, so they don't mark where it ends.
            let oldest = rows.filter { $0.pinned != true }.compactMap(\.activityDate).min() ?? .distantPast
            let known = Set(rows.map(\.id))
            if more { rows += older.filter { !known.contains($0.id) && ($0.activityDate ?? .distantPast) < oldest } }
            await cache.store(rows, full: false, asked: started)
        } else {
            var offset = 100
            while offset < (first.total ?? 0), rows.count < perSource {
                let next = try await page(limit: 100, offset: offset, extra: ["exclude_sources": Self.automated])
                if next.sessions.isEmpty { break }
                let known = Set(rows.map(\.id))
                let new = next.sessions.filter { !known.contains($0.id) }
                // Nothing new under a total that says there's more: asking again would never end.
                if new.isEmpty { break }
                rows += new
                offset += 100
            }
            await cache.store(rows, full: true, asked: started)
        }
        rows = await cache.withoutRemoved(rows, asked: started)
        return (rows, Set(rows.compactMap { $0.source?.lowercased() }), [])
    }

    public func scanSources(maxPages: Int) async throws -> Set<String> { [] }

    private struct Messages: Decodable { var messages: [HermesMessage] }

    public func messages(sessionID: String, limit: Int, offset: Int) async throws -> HermesClient.MessagePage {
        let data = try await connection.request("GET", path(sessionID) + "/messages", query: query([
            "limit": "\(min(500, limit))", "offset": "\(offset)", "order": "latest", "include_compacted": "true", "inline_images": "false"]))
        let rows = try decode(Messages.self, data).messages
        return HermesClient.MessagePage(messages: HermesClient.oldestFirst(rows), hasEarlier: rows.count >= limit)
    }

    public func createSession(title: String?) async throws -> HermesSession {
        HermesSession(id: try await connection.create(profile, title: title), source: "gui", title: title, started_at: .now, message_count: 0)
    }

    /// Edits carry the revision they were based on. If someone else got in first, look again and retry once.
    private func edit(_ id: String, _ send: (_ fence: [String: JSONValue]) async throws -> Void) async throws {
        for attempt in 0..<2 {
            let now = try await connection.json("GET", path(id) + "/mutation-snapshot", query: query())
            guard now["exists"].boolValue != false else { throw HermesError.server(status: 404, message: "This chat no longer exists.", code: nil) }
            do {
                return try await send(["request_id": .string(UUID().uuidString), "expected_revision": now["runtime_revision"],
                                       "expected_generation": now["runtime_generation"]])
            } catch HermesError.server(409, let message, let code) {
                if attempt == 0, !message.contains("busy") { continue }
                throw HermesError.server(status: 409, message: message.contains("busy") ? "The agent is working in this chat. Try again when it’s done." : message, code: code)
            }
        }
    }

    private func patch(_ id: String, _ changes: [String: JSONValue]) async throws {
        try await edit(id) { fence in
            _ = try await self.connection.request("PATCH", self.path(id), body: .object(
                fence.merging(changes) { a, _ in a }.merging(["profile": .string(self.profile)]) { a, _ in a }))
        }
    }

    public func renameSession(_ id: String, title: String) async throws { try await patch(id, ["title": .string(title)]) }
    public func setPinned(_ id: String, _ pinned: Bool) async throws { try await patch(id, ["pinned": .bool(pinned)]) }

    public func setArchived(_ id: String, _ archived: Bool) async throws {
        try await patch(id, ["archived": .bool(archived)])
        if archived { await cache.remove(id) }
    }

    public func deleteSession(_ id: String) async throws {
        try await edit(id) { fence in
            let items = fence.mapValues { v in v.stringValue ?? v.intValue.map(String.init) ?? "" }
            _ = try await self.connection.request("DELETE", self.path(id), query: self.query(items))
        }
        await cache.remove(id)
    }

    public func setModel(_ choice: ModelChoice, sessionID: String) async throws {
        try await connection.setModel(choice, profile: profile, stored: sessionID)
    }

    // MARK: Routines

    public func listJobs() async throws -> [HermesJob] {
        try decode(HermesJobList.self, try await connection.request("GET", "/api/cron/jobs", query: query())).jobs
    }

    public func routineRuns(of job: HermesJob, want: Int, maxPages: Int) async throws -> [HermesSession] {
        struct Runs: Decodable { var runs: [HermesSession] }
        let data = try await connection.request("GET", self.job(job.id, "/runs"), query: query(["limit": "\(want)"]))
        // Script-only runs have an output file rather than a transcript.
        return try decode(Runs.self, data).runs.filter { !$0.id.hasPrefix("cron_output:") }
    }

    /// The server answers when the job has finished, which can take minutes. Report what goes wrong
    /// at the start and leave the rest running.
    public func runJob(_ id: String) async throws {
        let work = Task { _ = try await self.connection.request("POST", self.job(id, "/trigger"), query: self.query(), timeout: HermesClient.turnTimeout) }
        let (outcome, report) = AsyncThrowingStream<Void, Error>.makeStream()
        Task { do { try await work.value; report.finish() } catch { report.finish(throwing: error) } }
        Task { try? await Task.sleep(for: .seconds(4)); report.finish() }
        for try await _ in outcome {}
    }

    public func pauseJob(_ id: String) async throws { _ = try await connection.request("POST", job(id, "/pause"), query: query()) }
    public func resumeJob(_ id: String) async throws { _ = try await connection.request("POST", job(id, "/resume"), query: query()) }

    public func createJob(name: String, schedule: String, prompt: String, deliver: String) async throws {
        _ = try await connection.request("POST", "/api/cron/jobs", query: query(), body: .object([
            "name": .string(name), "schedule": .string(schedule), "prompt": .string(prompt), "deliver": .string(deliver)]))
    }

    public func updateJob(_ id: String, _ changes: [String: String]) async throws {
        _ = try await connection.request("PUT", job(id), query: query(), body: .object(["updates": .object(changes.mapValues(JSONValue.string))]))
    }

    public func deleteJob(_ id: String) async throws { _ = try await connection.request("DELETE", job(id), query: query()) }

    // MARK: Models, skills and tools

    public func modelOptions() async throws -> ModelOptions {
        try decode(ModelOptions.self, try await connection.request("GET", "/api/model/options", query: query(["include_unconfigured": "false"])))
    }

    public func skills() async throws -> [HermesSkill] {
        struct Row: Decodable { var name: String; var description: String?; var category: String?; var enabled: Bool? }
        let rows = try decode([Row].self, try await connection.request("GET", "/api/skills", query: query()))
        return rows.filter { $0.enabled != false }.map { HermesSkill(name: $0.name, description: $0.description, category: $0.category) }
    }

    public func toolsets() async throws -> [HermesToolset] {
        try decode([HermesToolset].self, try await connection.request("GET", "/api/tools/toolsets", query: query()))
    }

    // MARK: Slash commands

    public func slashCommands() async throws -> [SlashCommand] { try await connection.slashCommands(profile) }

    public func runSlash(_ line: SlashLine, skill: Bool, sessionID: String) async throws -> SlashOutcome {
        try await connection.runSlash(profile, stored: sessionID, line: line, skill: skill)
    }

    public func undo(sessionID: String, row: String) async throws { try await connection.undo(profile, stored: sessionID, row: row) }

    public func compress(sessionID: String, focus: String) async throws -> String {
        try await connection.compress(profile, stored: sessionID, focus: focus)
    }

    // MARK: Turns

    public func upload(_ file: URL, name: String, sessionID: String) async throws -> String {
        try await connection.upload(file, name: name, profile: profile, stored: sessionID)
    }

    public func submitRun(sessionID: String, message: OutgoingMessage, idempotencyKey: String, model: ModelChoice?) async throws -> HermesClient.RunStatus {
        try await connection.submit(profile, stored: sessionID, message: message, key: idempotencyKey, model: model)
    }

    public func runStatus(_ runID: String) async throws -> HermesClient.RunStatus { try await connection.runStatus(runID, profile: profile) }

    public func runEvents(_ runID: String, after lastSeq: Int) -> AsyncThrowingStream<ChatStreamEvent, Error> {
        resolvingPictures(AsyncThrowingStream { continuation in
            let task = Task { [connection, profile] in await connection.listen(runID, profile: profile, after: lastSeq, continuation) }
            continuation.onTermination = { _ in task.cancel() }
        })
    }

    public func streamChat(sessionID: String, message: OutgoingMessage, server: ServerInfo) -> AsyncThrowingStream<ChatStreamEvent, Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    let run = try await self.submitRun(sessionID: sessionID, message: message, idempotencyKey: UUID().uuidString, model: nil)
                    continuation.yield(.started(runID: run.run_id))
                    for try await e in self.runEvents(run.run_id ?? "", after: -1) { continuation.yield(e) }
                    continuation.finish()
                } catch { continuation.finish(throwing: error) }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    /// The gateway sends the agent's pictures as paths on the server. Swap in the pictures themselves
    /// when the reply is complete, as the API server does.
    private func resolvingPictures(_ events: AsyncThrowingStream<ChatStreamEvent, Error>) -> AsyncThrowingStream<ChatStreamEvent, Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    var streamed = ""
                    for try await event in events {
                        switch event {
                        case .delta(let t): streamed += t
                        case .final(let text):
                            let paths = MessageContent.mediaTagPaths(in: streamed.isEmpty ? text : streamed)
                            continuation.yield(.final(paths.isEmpty ? text : await self.inline(paths, in: text)))
                            continue
                        default: break
                        }
                        continuation.yield(event)
                    }
                    continuation.finish()
                } catch { continuation.finish(throwing: error) }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    private func inline(_ paths: [String], in text: String) async -> String {
        var out = text
        for path in paths.prefix(12) {
            guard let url = await picture(atPath: path) else { continue }
            for quote in ["", "\"", "'", "`"] {
                guard let tag = out.range(of: "MEDIA:" + quote + path + quote) else { continue }
                out.replaceSubrange(tag, with: "![image](\(url))")
                break
            }
        }
        return out
    }

    public func picture(atPath path: String) async -> String? {
        guard ["png", "jpg", "jpeg", "gif", "webp"].contains((path as NSString).pathExtension.lowercased()) else { return nil }
        // The second only reads Hermes' own picture folders, but exists on more servers.
        let url = (try? await connection.json("GET", "/api/fs/read-data-url", query: query(["path": path])))?["dataUrl"].stringValue
        if let url, url.hasPrefix("data:image/") { return url }
        return (try? await connection.json("GET", "/api/media", query: query(["path": path])))?["data_url"].stringValue
    }

    public func file(atPath path: String) async throws -> URL {
        do { return try await connection.download("/api/fs/download", query: query(["path": path])) } catch let error as HermesError {
            // Older servers have no downloads, but some hand over pictures.
            guard case .server(404, _, _) = error, let url = await picture(atPath: path), let data = MessageContent.decodeDataURL(url).0 else { throw error }
            let file = FileManager.default.temporaryDirectory.appending(path: "cohort-" + UUID().uuidString)
            try data.write(to: file)
            return file
        }
    }

    public func respond(toApproval prompt: RunPrompt, runID: String, choice: String) async throws {
        try await connection.respond(prompt, run: runID, profile: profile, value: choice)
    }

    public func respond(toQuestion prompt: RunPrompt, runID: String, answer: String) async throws {
        try await connection.respond(prompt, run: runID, profile: profile, value: answer)
    }

    public func steer(_ runID: String, text: String) async throws { try await connection.steer(runID, profile: profile, text: text) }
    public func stopRun(_ runID: String) async { await connection.stop(runID, profile: profile) }

    public func resolveUnknownRun(_ status: HermesClient.RunStatus, runID: String) async throws {
        try await connection.resolveUnknown(runID, profile: profile, status)
    }
}

/// The chats this bot had last time, so a refresh only has to read the newest page.
private actor SessionCache {
    private var rows: [HermesSession] = []
    private var fullAt = Date.distantPast
    private var removed: [String: Date] = [:]

    func rows(notOlderThan seconds: TimeInterval) -> [HermesSession]? {
        Date.now.timeIntervalSince(fullAt) < seconds ? rows : nil
    }
    func store(_ new: [HermesSession], full: Bool, asked: Date) {
        rows = withoutRemoved(new, asked: asked)
        if full { fullAt = .now }
    }
    func withoutRemoved(_ list: [HermesSession], asked: Date) -> [HermesSession] {
        list.filter { s in removed[s.id].map { $0 < asked } ?? true }
    }
    func remove(_ id: String) {
        removed[id] = .now
        rows.removeAll { $0.id == id }
    }
}

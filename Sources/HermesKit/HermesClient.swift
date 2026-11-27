import Foundation

/// Where an agent lives: an API server base URL plus an optional multiplexed profile.
public struct HermesEndpoint: Sendable, Hashable, Codable {
    public var baseURL: URL
    /// `nil` / "default" → unprefixed routes. Anything else → `/p/<profile>/…`.
    public var profile: String?

    public init(baseURL: URL, profile: String? = nil) {
        self.baseURL = baseURL
        let trimmed = profile?.trimmingCharacters(in: .whitespaces).lowercased()
        self.profile = (trimmed?.isEmpty ?? true) || trimmed == "default" ? nil : trimmed
    }

    /// Accepts "host:8642", "https://host:8642/", "https://host:8642/v1", "…/p/helix".
    public static func parse(_ raw: String, profile: String? = nil) throws -> HermesEndpoint {
        var s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !s.isEmpty else { throw HermesError.invalidURL(raw) }
        if !s.contains("://") {
            let isLocal = s.hasPrefix("localhost") || s.hasPrefix("127.") || s.hasPrefix("[::1]")
            s = (isLocal ? "http://" : "https://") + s
        }
        guard var comps = URLComponents(string: s), let scheme = comps.scheme?.lowercased(),
              ["http", "https"].contains(scheme), let host = comps.host, !host.isEmpty
        else { throw HermesError.invalidURL(raw) }
        var path = comps.path
        var detectedProfile = profile
        // Strip a pasted /p/<profile> suffix and an OpenAI-style /v1 suffix.
        if let range = path.range(of: #"/p/([A-Za-z0-9_-]+)/?"#, options: .regularExpression) {
            let segment = path[range].split(separator: "/")
            if segment.count >= 2, detectedProfile?.isEmpty ?? true { detectedProfile = String(segment[1]) }
            path.removeSubrange(range)
        }
        if path.hasSuffix("/v1") || path.hasSuffix("/v1/") { path = path.replacingOccurrences(of: #"/v1/?$"#, with: "", options: .regularExpression) }
        while path.hasSuffix("/") { path.removeLast() }
        comps.path = path
        comps.query = nil
        comps.fragment = nil
        guard let url = comps.url else { throw HermesError.invalidURL(raw) }
        return HermesEndpoint(baseURL: url, profile: detectedProfile)
    }

    public var displayHost: String {
        var h = baseURL.host() ?? baseURL.absoluteString
        if let port = baseURL.port { h += ":\(port)" }
        return h
    }

    func url(_ path: String, query: [URLQueryItem] = [], prefixed: Bool = true) -> URL {
        var comps = URLComponents(url: baseURL, resolvingAgainstBaseURL: false)!
        let prefix = (prefixed ? profile.map { "/p/\($0)" } : nil) ?? ""
        comps.path = comps.path + prefix + path
        if !query.isEmpty { comps.queryItems = query }
        return comps.url!
    }
}

/// What a connected server can do. Built once by `HermesClient.negotiate()`.
public struct ServerInfo: Sendable, Hashable {
    public enum Tier: String, Sendable, Hashable {
        /// /api/sessions + streaming session chat (Hermes builds with /v1/capabilities `session_chat_streaming`).
        case full
        /// /api/sessions history, synchronous session chat only.
        case sessionsNoStreaming
        /// Older builds: /v1/chat/completions + X-Hermes-Session-Id only. No history browser.
        case chatOnly
    }

    public var version: String?
    public var agentModelName: String
    public var tier: Tier
    public var canListJobs: Bool
    public var features: [String: Bool]

    public var canBrowseHistory: Bool { tier != .chatOnly }

    /// `/v1/runs`: the agent works independently of this connection, so a reply keeps going if
    /// you switch chats, lose Wi-Fi or quit, and the event stream can be picked up again later.
    public var supportsRuns: Bool {
        tier == .full && features["run_submission"] == true && features["run_events_sse"] == true
    }

    /// Human-readable caveat to show in the UI when running in a reduced mode.
    public var limitationNote: String? {
        switch tier {
        case .full: nil
        case .sessionsNoStreaming: "Hermes \(version ?? "") doesn’t stream replies over the sessions API. Replies appear when complete. Update Hermes for live streaming."
        case .chatOnly: "Hermes \(version ?? "") is too old to list past chats. You can still chat. Update Hermes (hermes update) to see history."
        }
    }
}

/// Events produced while an agent turn streams.
public enum ChatStreamEvent: Sendable, Equatable {
    case started(runID: String?)
    case delta(String)
    case commentary(String)
    case reasoning(String)
    case toolStarted(name: String, preview: String?)
    case toolFinished(name: String, failed: Bool)
    case approvalRequested(String)
    /// The finished reply as the server resolved it: image `MEDIA:` tags become `data:` images.
    case final(String)
    /// Position in a run's event stream (resume after it with `last_seq`).
    case checkpoint(Int)
    case completed
}

public final class HermesClient: Sendable {
    public let endpoint: HermesEndpoint
    private let apiKey: String
    private let session: URLSession

    public init(endpoint: HermesEndpoint, apiKey: String, session: URLSession? = nil) {
        self.endpoint = endpoint
        self.apiKey = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        if let session {
            self.session = session
        } else {
            let config = URLSessionConfiguration.ephemeral
            config.timeoutIntervalForRequest = 30
            config.timeoutIntervalForResource = 60 * 30  // long agent turns
            config.httpAdditionalHeaders = ["User-Agent": "Cohort/1.0 (macOS)", "Accept": "application/json"]
            self.session = URLSession(configuration: config)
        }
    }

    // MARK: Negotiation

    /// Probe the server and work out which API generation it speaks. Throws a specific,
    /// user-presentable `HermesError` for every way this can go wrong.
    public func negotiate() async throws -> ServerInfo {
        // 1. Unauthenticated health — tells us "is this Hermes at all" and the version.
        let health: HermesHealth
        do {
            health = try await get("/health", auth: false, as: HermesHealth.self)
        } catch HermesError.server(404, _, let code) where code == "profile_unknown" || code == "profile_not_served" {
            throw HermesError.profileNotFound(endpoint.profile ?? "default")
        } catch HermesError.server(404, _, _) {
            // Very old builds lacked /health but still had /v1/models; fall through.
            health = HermesHealth(status: nil, platform: nil, version: nil)
        }
        if let platform = health.platform, platform != "hermes-agent" {
            throw HermesError.notHermes(detail: "It reports platform “\(platform)”.")
        }

        // 2. Authenticated model list — validates the key; oldest route every API server has.
        let models: HermesModelList
        do {
            models = try await get("/v1/models", as: HermesModelList.self)
        } catch HermesError.server(404, _, _) {
            throw HermesError.incompatibleVersion(
                serverVersion: health.version,
                reason: "This server has no /v1/models endpoint, so it predates the Hermes API server this app needs.")
        }
        let modelName = models.data.first(where: { $0.parent == nil })?.id ?? models.data.first?.id ?? endpoint.profile ?? "hermes-agent"

        // 3. Capabilities — absent on older builds; fall back to probing.
        var caps: HermesCapabilities?
        do {
            caps = try await get("/v1/capabilities", as: HermesCapabilities.self)
        } catch HermesError.server(404, _, _) {
            caps = nil
        }

        let tier: ServerInfo.Tier
        if let caps {
            if caps.supports("session_chat_streaming") { tier = .full }
            else if caps.supports("session_chat") { tier = .sessionsNoStreaming }
            else { tier = .chatOnly }
        } else {
            // Pre-capabilities build: does it at least list sessions?
            tier = (try? await get("/api/sessions", query: [.init(name: "limit", value: "1")], as: HermesSessionList.self)) != nil
                ? .sessionsNoStreaming : .chatOnly
        }
        var features: [String: Bool] = [:]
        for (k, v) in caps?.features ?? [:] { features[k] = v.isTruthy }
        let jobsEndpoint = caps?.endpoints?.keys.contains(where: { $0.hasPrefix("job") }) ?? false
        return ServerInfo(
            version: health.version, agentModelName: modelName, tier: tier,
            canListJobs: jobsEndpoint || caps != nil, features: features)
    }

    // MARK: Sessions

    /// `include_children=true`: Discord/Telegram chats continue in a *child* session after each daily
    /// reset, and forks are children too — without it the unfiltered list silently drops them.
    public func listSessions(limit: Int = 100, offset: Int = 0, source: String? = nil, title: String? = nil) async throws -> HermesSessionList {
        var query: [URLQueryItem] = [.init(name: "limit", value: "\(limit)"), .init(name: "offset", value: "\(offset)"),
                                     .init(name: "include_children", value: "true")]
        if let source { query.append(.init(name: "source", value: source)) }
        if let title { query.append(.init(name: "title", value: title)) }
        return try await get("/api/sessions", query: query, as: HermesSessionList.self)
    }

    /// Every distinct non-automated `source` in the agent's history. Rare platforms (e.g. `oneshot`)
    /// can be buried under thousands of cron runs, so page through the recency list once; callers
    /// cache the answer and pick up new sources from `listSessions` polling afterwards.
    public func scanSources(maxPages: Int = 60) async throws -> Set<String> {
        var found: Set<String> = []
        for page in 0..<maxPages {
            let list = try await listSessions(limit: 200, offset: page * 200)
            for s in list.data { if let src = s.source?.lowercased(), !src.isEmpty { found.insert(src) } }
            if list.has_more != true || list.data.count < 200 { break }
        }
        return found.subtracting(SessionClassifier.automatedSources)
    }

    /// Platforms where a person talks to the agent. Probed on connect; afterwards only the
    /// sources that actually returned chats are re-queried.
    public static let conversationalSources: Set<String> = [
        "discord", "telegram", "slack", "whatsapp", "signal", "matrix", "mattermost", "teams", "email",
        "sms", "imessage", "api_server", "cli", "tui", "gui", "local", "desktop", "webui", "oneshot", "acp",
    ]

    /// Real conversations, even when cron runs dominate the recency-ordered list.
    ///
    /// A busy agent's cron jobs can create thousands of sessions, so the newest page alone holds
    /// almost no chats (observed: 984 of the newest 1000 were cron). Instead, take the newest page
    /// (recent activity + discovers unknown sources), then query each conversational source with the
    /// `source=` filter in parallel. Returns the merged sessions and the sources that had any.
    public func listConversations(probing sources: Set<String>, perSource: Int = 1000) async throws
        -> (sessions: [HermesSession], activeSources: Set<String>) {
        let recent = try await listSessions(limit: 200).data
        let discovered = Set(recent.compactMap { $0.source?.lowercased() })
            .filter { !SessionClassifier.automatedSources.contains($0) }
        let toQuery = sources.union(discovered)
        var byID: [String: HermesSession] = [:]
        for s in recent { byID[s.id] = s }
        var active = discovered
        try await withThrowingTaskGroup(of: (String, [HermesSession]).self) { group in
            for source in toQuery {
                group.addTask {
                    // Page through the whole platform (busy Discord DMs easily pass one page).
                    var rows: [HermesSession] = []
                    while rows.count < perSource {
                        let page = try await self.listSessions(limit: 200, offset: rows.count, source: source)
                        rows += page.data
                        if page.has_more != true || page.data.count < 200 { break }
                    }
                    return (source, rows)
                }
            }
            for try await (source, sessions) in group {
                // Old builds ignore `source=`; keep only rows that really match.
                let matching = sessions.filter { ($0.source ?? "").lowercased() == source }
                if !matching.isEmpty { active.insert(source) }
                for s in matching { byID[s.id] = s }
            }
        }
        return (Array(byID.values), active)
    }

    /// One page of a transcript, newest page first (`offset` counts back from the latest message),
    /// returned oldest-first. `include_compacted` keeps turns that context compaction folded away,
    /// which a transcript needs. Older builds ignore the extra parameters and return everything.
    public func messages(sessionID: String, limit: Int = 200, offset: Int = 0) async throws -> MessagePage {
        let list = try await get("/api/sessions/\(escape(sessionID))/messages", query: [
            .init(name: "inline_images", value: "false"), .init(name: "order", value: "latest"),
            .init(name: "include_compacted", value: "true"),
            .init(name: "limit", value: "\(limit)"), .init(name: "offset", value: "\(offset)")],
            as: HermesMessageList.self)
        let sorted = list.data.enumerated().sorted { a, b in
            let ta = a.element.timestamp?.date, tb = b.element.timestamp?.date
            if let ta, let tb, ta != tb { return ta < tb }
            return a.offset > b.offset   // "latest" order: later index = older
        }.map(\.element)
        // A server that ignored `order` hands back oldest-first already; the sort above handles both.
        return MessagePage(messages: sorted, hasEarlier: list.data.count >= limit)
    }

    public struct MessagePage: Sendable {
        public var messages: [HermesMessage]
        public var hasEarlier: Bool
    }

    /// Past runs of a routine. The scheduler titles each run "<job name> · <Mon d HH:MM>". The API's
    /// `title` filter is documented as a substring match but is exact on 0.23.3, so if it finds
    /// nothing, walk the cron history newest-first and match the prefix ourselves.
    public func routineRuns(of job: HermesJob, want: Int = 24, maxPages: Int = 15) async throws -> [HermesSession] {
        guard let name = job.name, !name.isEmpty else { return [] }
        let prefix = name + " · "
        let matches: (HermesSession) -> Bool = { ($0.title ?? "").hasPrefix(prefix) || SessionClassifier.cronJobID(of: $0) == job.id }
        let newestFirst: (HermesSession, HermesSession) -> Bool = { ($0.activityDate ?? .distantPast) > ($1.activityDate ?? .distantPast) }
        if let fast = try? await listSessions(limit: 50, source: "cron", title: name).data.filter(matches), !fast.isEmpty {
            return fast.sorted(by: newestFirst)
        }
        var found: [HermesSession] = []
        for page in 0..<maxPages {
            let list = try await listSessions(limit: 200, offset: page * 200, source: "cron")
            found += list.data.filter(matches)
            if found.count >= want || list.has_more != true || list.data.count < 200 { break }
        }
        return found.sorted(by: newestFirst)
    }

    public func runJob(_ id: String) async throws { _ = try await send("POST", "/api/jobs/\(escape(id))/run", body: [String: String]()) }
    public func pauseJob(_ id: String) async throws { _ = try await send("POST", "/api/jobs/\(escape(id))/pause", body: [String: String]()) }
    public func resumeJob(_ id: String) async throws { _ = try await send("POST", "/api/jobs/\(escape(id))/resume", body: [String: String]()) }

    public func createSession(title: String? = nil) async throws -> HermesSession {
        var body: [String: String] = [:]
        if let title { body["title"] = title }
        let data = try await send("POST", "/api/sessions", body: body)
        // Some builds wrap in {"session": …}, others return the row directly.
        struct Wrapped: Decodable { var session: HermesSession?; var data: HermesSession? }
        if let w = try? JSONDecoder().decode(Wrapped.self, from: data), let s = w.session ?? w.data { return s }
        return try decode(HermesSession.self, data)
    }

    public func renameSession(_ id: String, title: String) async throws {
        _ = try await send("PATCH", "/api/sessions/\(escape(id))", body: ["title": title])
    }

    /// Soft-hide a chat (messages kept, still resumable). PATCH accepts exactly
    /// title / end_reason / pinned / archived / hidden / unread.
    public func setArchived(_ id: String, _ archived: Bool) async throws {
        _ = try await send("PATCH", "/api/sessions/\(escape(id))", body: ["archived": archived])
    }

    public func deleteSession(_ id: String) async throws {
        _ = try await send("DELETE", "/api/sessions/\(escape(id))", body: nil as [String: String]?)
    }

    // MARK: Jobs

    public func listJobs() async throws -> [HermesJob] {
        try await get("/api/jobs", query: [.init(name: "include_disabled", value: "true")], as: HermesJobList.self).jobs
    }

    // MARK: Chat

    /// Stream one agent turn. Picks the best transport the server supports.
    public func streamChat(sessionID: String, message: String, server: ServerInfo) -> AsyncThrowingStream<ChatStreamEvent, Error> {
        streamChat(sessionID: sessionID, message: OutgoingMessage(text: message), server: server)
    }

    /// Stream one agent turn, with any images as `image_url` parts.
    public func streamChat(sessionID: String, message outgoing: OutgoingMessage, server: ServerInfo) -> AsyncThrowingStream<ChatStreamEvent, Error> {
        let message = outgoing.content
        switch server.tier {
        case .full:
            return sseStream(method: "POST", path: "/api/sessions/\(escape(sessionID))/chat/stream",
                             body: ["message": message], headers: [:], parse: Self.parseSessionEvent)
        case .sessionsNoStreaming:
            return AsyncThrowingStream { continuation in
                let task = Task {
                    do {
                        continuation.yield(.started(runID: nil))
                        let data = try await self.send("POST", "/api/sessions/\(self.escape(sessionID))/chat", body: ["message": message])
                        if let text = Self.extractReplyText(data) { continuation.yield(.delta(text)) }
                        continuation.yield(.completed)
                        continuation.finish()
                    } catch { continuation.finish(throwing: error) }
                }
                continuation.onTermination = { _ in task.cancel() }
            }
        case .chatOnly:
            let body: [String: AnyEncodable] = [
                "model": AnyEncodable(server.agentModelName),
                "stream": AnyEncodable(true),
                "messages": AnyEncodable([["role": AnyEncodable("user"), "content": AnyEncodable(message)]]),
            ]
            return sseStream(method: "POST", path: "/v1/chat/completions", body: body,
                             headers: ["X-Hermes-Session-Id": sessionID], parse: Self.parseCompletionsEvent)
        }
    }

    // MARK: Runs

    public struct RunStatus: Decodable, Sendable {
        public var run_id: String?
        public var status: String
        public var session_id: String?
        public var output: String?
        public var error: String?

        /// Still working (or waiting on you) on the server.
        public var isActive: Bool { ["queued", "running", "waiting_for_approval", "waiting_for_clarify", "stopping"].contains(status) }
    }

    /// Start a turn as a server-side run and return its id immediately. The idempotency key makes
    /// a retried submit (after a dropped connection) land on the same run.
    public func submitRun(sessionID: String, message: String, idempotencyKey: String) async throws -> RunStatus {
        var r = try request("POST", "/v1/runs", body: ["input": message, "session_id": sessionID])
        r.setValue(idempotencyKey, forHTTPHeaderField: "Idempotency-Key")
        return try decode(RunStatus.self, try await execute(r))
    }

    public func runStatus(_ runID: String) async throws -> RunStatus {
        try await get("/v1/runs/\(escape(runID))", as: RunStatus.self)
    }

    /// A run's events from just after `lastSeq` (-1 replays everything still buffered).
    public func runEvents(_ runID: String, after lastSeq: Int = -1) -> AsyncThrowingStream<ChatStreamEvent, Error> {
        sseStream(method: "GET", path: "/v1/runs/\(escape(runID))/events",
                  query: lastSeq >= 0 ? [URLQueryItem(name: "last_seq", value: String(lastSeq))] : [],
                  body: nil as [String: String]?, headers: [:], synthesizeCompletion: false, parse: Self.parseRunEvent)
    }

    static func parseRunEvent(_ e: SSEEvent) throws -> [ChatStreamEvent] {
        guard let data = e.data.data(using: .utf8),
              let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return [] }
        var out: [ChatStreamEvent] = []
        let seq = (obj["seq"] as? Int) ?? e.id.flatMap(Int.init)
        let name = (obj["event"] as? String) ?? e.event ?? ""
        switch name {
        case "message.delta":
            if let d = obj["delta"] as? String, !d.isEmpty { out.append(.delta(d)) }
        case "reasoning.available":
            out.append(.reasoning(obj["text"] as? String ?? ""))
        case "tool.started":
            out.append(.toolStarted(name: obj["tool"] as? String ?? "tool", preview: obj["preview"] as? String))
        case "tool.completed":
            out.append(.toolFinished(name: obj["tool"] as? String ?? "tool", failed: obj["error"] as? Bool ?? false))
        case "approval.request":
            out.append(.approvalRequested(obj["description"] as? String ?? obj["command"] as? String ?? "The agent is waiting for approval."))
        case "run.completed":
            if let seq { out.append(.checkpoint(seq)) }
            if let output = obj["output"] as? String { out.append(.final(output)) }
            out.append(.completed)
            return out
        case "run.failed":
            throw HermesError.runFailed((obj["error"] as? String) ?? "The run failed on the server.")
        case "run.cancelled", "run.interrupted", "run.stopped":
            throw HermesError.runFailed(obj["error"] as? String ?? "The run was stopped on the server.")
        default:
            break
        }
        if let seq { out.append(.checkpoint(seq)) }
        return out
    }

    /// Ask the server to stop a run (best effort).
    public func stopRun(_ runID: String) async {
        _ = try? await send("POST", "/v1/runs/\(escape(runID))/stop", body: [String: String]())
    }

    // MARK: Event parsing

    static func parseSessionEvent(_ e: SSEEvent) throws -> [ChatStreamEvent] {
        guard let data = e.data.data(using: .utf8),
              let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return [] }
        let name = e.event ?? (obj["type"] as? String) ?? (obj["event"] as? String) ?? ""
        switch name {
        case "run.started": return [.started(runID: obj["run_id"] as? String)]
        case "assistant.delta": return (obj["delta"] as? String).map { [.delta($0)] } ?? []
        case "assistant.commentary":
            if obj["already_streamed"] as? Bool == true { return [] }
            return (obj["text"] as? String).map { [.commentary($0)] } ?? []
        case "tool.progress":
            if (obj["tool_name"] as? String) == "_thinking", let d = obj["delta"] as? String { return [.reasoning(d)] }
            return []
        case "tool.started":
            return [.toolStarted(name: obj["tool_name"] as? String ?? "tool", preview: obj["preview"] as? String)]
        case "tool.completed", "tool.failed":
            return [.toolFinished(name: obj["tool_name"] as? String ?? "tool", failed: name == "tool.failed")]
        case "approval.requested", "run.approval_requested":
            return [.approvalRequested(obj["description"] as? String ?? obj["command"] as? String ?? "The agent is waiting for approval.")]
        case "assistant.completed":
            return (obj["content"] as? String).map { [.final($0)] } ?? []
        case "run.completed":
            return [.completed]
        case "run.failed", "error":
            let msg = (obj["error"] as? String) ?? ((obj["error"] as? [String: Any])?["message"] as? String) ?? (obj["message"] as? String) ?? ""
            throw HermesError.runFailed(msg)
        case "run.cancelled", "run.interrupted":
            throw HermesError.runFailed("The run was \(name == "run.cancelled" ? "cancelled" : "interrupted") on the server.")
        default: return []
        }
    }

    static func parseCompletionsEvent(_ e: SSEEvent) throws -> [ChatStreamEvent] {
        if e.data == "[DONE]" { return [.completed] }
        guard let data = e.data.data(using: .utf8),
              let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return [] }
        if e.event == "hermes.tool.progress" {
            return [.toolStarted(name: obj["tool"] as? String ?? obj["tool_name"] as? String ?? "tool", preview: obj["label"] as? String)]
        }
        if let err = obj["error"] as? [String: Any] { throw HermesError.runFailed(err["message"] as? String ?? "") }
        guard let choice = (obj["choices"] as? [[String: Any]])?.first else { return [] }
        var out: [ChatStreamEvent] = []
        if let delta = choice["delta"] as? [String: Any] {
            if let r = delta["reasoning_content"] as? String ?? delta["reasoning"] as? String, !r.isEmpty { out.append(.reasoning(r)) }
            if let c = delta["content"] as? String, !c.isEmpty { out.append(.delta(c)) }
        }
        return out
    }

    static func extractReplyText(_ data: Data) -> String? {
        guard let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return nil }
        for key in ["reply", "output_text", "content", "text", "response"] {
            if let s = obj[key] as? String { return s }
        }
        if let msg = obj["message"] as? [String: Any], let s = msg["content"] as? String { return s }
        if let choices = obj["choices"] as? [[String: Any]], let m = choices.first?["message"] as? [String: Any] {
            return m["content"] as? String
        }
        return nil
    }

    // MARK: Transport

    private func sseStream<Body: Encodable & Sendable>(
        method: String, path: String, query: [URLQueryItem] = [], body: Body?, headers: [String: String],
        synthesizeCompletion: Bool = true,
        parse: @escaping @Sendable (SSEEvent) throws -> [ChatStreamEvent]
    ) -> AsyncThrowingStream<ChatStreamEvent, Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    var request = try self.request(method, path, query: query, body: body)
                    request.setValue("text/event-stream", forHTTPHeaderField: "Accept")
                    request.timeoutInterval = 60 * 30
                    for (k, v) in headers { request.setValue(v, forHTTPHeaderField: k) }
                    let (bytes, response) = try await self.perform { try await self.session.bytes(for: request, delegate: NoRedirects.shared) }
                    guard let http = response as? HTTPURLResponse else { throw HermesError.decoding("No HTTP response") }
                    if !(200..<300).contains(http.statusCode) {
                        var data = Data()
                        for try await b in bytes { data.append(b); if data.count > 64_000 { break } }
                        throw self.mapStatus(http, data: data)
                    }
                    var parser = SSEParser()
                    var finished = false
                    for try await line in bytes.rawLines() {
                        if let event = parser.feed(line: line) {
                            for e in try parse(event) {
                                continuation.yield(e)
                                if e == .completed { finished = true }
                            }
                        }
                    }
                    if let event = parser.flush() { for e in try parse(event) { continuation.yield(e) } }
                    // A run's stream can close early (proxy timeout, server restart); its caller
                    // checks the run's status rather than treating that as the end of the reply.
                    if !finished && synthesizeCompletion { continuation.yield(.completed) }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    private func escape(_ id: String) -> String {
        id.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed.subtracting(CharacterSet(charactersIn: "/"))) ?? id
    }

    private func request<Body: Encodable>(_ method: String, _ path: String, query: [URLQueryItem] = [], body: Body?, auth: Bool = true) throws -> URLRequest {
        var r = URLRequest(url: endpoint.url(path, query: query))
        r.httpMethod = method
        if auth { r.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization") }
        if let body {
            r.setValue("application/json", forHTTPHeaderField: "Content-Type")
            r.httpBody = try JSONEncoder().encode(body)
        }
        return r
    }

    private func get<T: Decodable>(_ path: String, query: [URLQueryItem] = [], auth: Bool = true, as: T.Type) async throws -> T {
        let r = try request("GET", path, query: query, body: nil as [String: String]?, auth: auth)
        return try decode(T.self, try await execute(r))
    }

    @discardableResult
    private func send<Body: Encodable>(_ method: String, _ path: String, body: Body?) async throws -> Data {
        try await execute(try request(method, path, body: body))
    }

    private func execute(_ request: URLRequest) async throws -> Data {
        let (data, response) = try await perform { try await self.session.data(for: request, delegate: NoRedirects.shared) }
        guard let http = response as? HTTPURLResponse else { throw HermesError.decoding("No HTTP response") }
        guard (200..<300).contains(http.statusCode) else { throw mapStatus(http, data: data) }
        return data
    }

    private func perform<T>(_ op: () async throws -> T) async throws -> T {
        do {
            return try await op()
        } catch let e as URLError {
            throw HermesError.from(e, host: endpoint.displayHost)
        } catch is CancellationError {
            throw HermesError.cancelled
        }
    }

    private func decode<T: Decodable>(_ type: T.Type, _ data: Data) throws -> T {
        do {
            return try JSONDecoder().decode(T.self, from: data)
        } catch {
            if Self.looksLikeHTML(data) { throw HermesError.notHermes(detail: "It answered with a web page instead of JSON.") }
            throw HermesError.decoding("\(T.self): \(Self.describe(error))")
        }
    }

    func mapStatus(_ http: HTTPURLResponse, data: Data) -> HermesError {
        let status = http.statusCode
        let (message, code) = Self.errorMessage(data)
        // The dashboard answers API paths with a redirect to /login (or a session_expired 401).
        if (300..<400).contains(status), let loc = http.value(forHTTPHeaderField: "Location"), loc.contains("/login") {
            return .dashboardNotAPIServer
        }
        if code == "session_expired" || code == "unauthenticated" || message.contains("login_url") { return .dashboardNotAPIServer }
        switch status {
        case 300..<400: return .notHermes(detail: "It redirected to \(http.value(forHTTPHeaderField: "Location") ?? "another address").")
        case 401: return .unauthorized(profileScoped: endpoint.profile != nil)
        case 403: return .forbidden(message)
        case 404 where code == "profile_unknown" || code == "profile_not_served":
            return .profileNotFound(endpoint.profile ?? "default")
        case _ where (status == 502 || status == 504) && (message.isEmpty || Self.looksLikeHTML(data)):
            return .unreachable(host: endpoint.displayHost, reason:
                "A proxy (such as Tailscale Serve or nginx) answered with HTTP \(status), but the Hermes API server behind it isn’t responding.")
        case 429:
            return .rateLimited(retryAfter: http.value(forHTTPHeaderField: "Retry-After").flatMap(Int.init))
        case 503 where code?.contains("concurrency") == true || code == "too_many_runs":
            return .rateLimited(retryAfter: http.value(forHTTPHeaderField: "Retry-After").flatMap(Int.init))
        default:
            if Self.looksLikeHTML(data) && status != 404 { return .notHermes(detail: "It answered with a web page (HTTP \(status)).") }
            return .server(status: status, message: message, code: code)
        }
    }

    /// Hermes uses `{"error": {"message", "code"}}` (OpenAI routes), `{"error": "…", "code"}`
    /// (jobs/profile routes) and FastAPI's `{"detail": …}` (dashboard). Read them all.
    static func errorMessage(_ data: Data) -> (String, String?) {
        guard let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            let text = String(decoding: data.prefix(300), as: UTF8.self)
            return (looksLikeHTML(data) ? "" : text.trimmingCharacters(in: .whitespacesAndNewlines), nil)
        }
        if let err = obj["error"] as? [String: Any] {
            return (err["message"] as? String ?? "", err["code"] as? String ?? err["type"] as? String)
        }
        if let err = obj["error"] as? String {
            let detail = obj["detail"] as? String
            let code = obj["code"] as? String ?? (obj["login_url"] != nil ? err : nil)
            return (detail.map { "\(err): \($0)" } ?? err, code)
        }
        if let detail = obj["detail"] as? String { return (detail, nil) }
        return ("", nil)
    }

    static func looksLikeHTML(_ data: Data) -> Bool {
        let head = String(decoding: data.prefix(200), as: UTF8.self).lowercased()
        return head.contains("<!doctype html") || head.contains("<html")
    }

    static func describe(_ error: Error) -> String {
        switch error {
        case DecodingError.keyNotFound(let key, _): "missing “\(key.stringValue)”"
        case DecodingError.typeMismatch(_, let ctx), DecodingError.valueNotFound(_, let ctx), DecodingError.dataCorrupted(let ctx):
            ctx.codingPath.map(\.stringValue).joined(separator: ".") + " " + ctx.debugDescription
        default: error.localizedDescription
        }
    }
}

/// Refuses redirects so a dashboard `302 → /login` surfaces as a clear error instead of HTML.
final class NoRedirects: NSObject, URLSessionTaskDelegate, Sendable {
    static let shared = NoRedirects()
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest) async -> URLRequest? { nil }
}

struct AnyEncodable: Encodable, Sendable {
    private let encodeFn: @Sendable (Encoder) throws -> Void
    init<T: Encodable & Sendable>(_ value: T) { encodeFn = { try value.encode(to: $0) } }
    func encode(to encoder: Encoder) throws { try encodeFn(encoder) }
}

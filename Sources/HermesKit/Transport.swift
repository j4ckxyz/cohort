import Foundation

/// One bot, however Cohort reaches it: `HermesClient` (API server, API key) or `GatewayClient`
/// (gateway, username and password).
public protocol HermesTransport: AnyObject, Sendable {
    func negotiate() async throws -> ServerInfo
    /// Fires when the server says its chats changed. Nil for servers that have to be polled.
    func changes() async -> AsyncStream<Void>?

    func listSessions(limit: Int, offset: Int, source: String?, title: String?) async throws -> HermesSessionList
    func listConversations(probing sources: Set<String>, perSource: Int) async throws
        -> (sessions: [HermesSession], activeSources: Set<String>, failedSources: Set<String>)
    func scanSources(maxPages: Int) async throws -> Set<String>
    func messages(sessionID: String, limit: Int, offset: Int) async throws -> HermesClient.MessagePage
    func createSession(title: String?) async throws -> HermesSession
    func renameSession(_ id: String, title: String) async throws
    func setPinned(_ id: String, _ pinned: Bool) async throws
    func setArchived(_ id: String, _ archived: Bool) async throws
    func deleteSession(_ id: String) async throws
    func setModel(_ choice: ModelChoice, sessionID: String) async throws

    func listJobs() async throws -> [HermesJob]
    func routineRuns(of job: HermesJob, want: Int, maxPages: Int) async throws -> [HermesSession]
    func runJob(_ id: String) async throws
    func pauseJob(_ id: String) async throws
    func resumeJob(_ id: String) async throws
    func createJob(name: String, schedule: String, prompt: String, deliver: String) async throws
    func updateJob(_ id: String, _ changes: [String: String]) async throws
    func deleteJob(_ id: String) async throws

    func modelOptions() async throws -> ModelOptions
    func skills() async throws -> [HermesSkill]
    func toolsets() async throws -> [HermesToolset]

    func streamChat(sessionID: String, message: OutgoingMessage, server: ServerInfo) -> AsyncThrowingStream<ChatStreamEvent, Error>
    func submitRun(sessionID: String, message: OutgoingMessage, idempotencyKey: String, model: ModelChoice?) async throws -> HermesClient.RunStatus
    func runStatus(_ runID: String) async throws -> HermesClient.RunStatus
    func runEvents(_ runID: String, after lastSeq: Int) -> AsyncThrowingStream<ChatStreamEvent, Error>
    func respond(toApproval prompt: RunPrompt, runID: String, choice: String) async throws
    func respond(toQuestion prompt: RunPrompt, runID: String, answer: String) async throws
    func steer(_ runID: String, text: String) async throws
    func stopRun(_ runID: String) async
    func resolveUnknownRun(_ status: HermesClient.RunStatus, runID: String) async throws

    /// What can be run by typing `/name`. Empty where the server runs none.
    func slashCommands() async throws -> [SlashCommand]
    func runSlash(_ line: SlashLine, skill: Bool, sessionID: String) async throws -> SlashOutcome
    /// Take back the newest of your messages (`row`) and everything after it.
    func undo(sessionID: String, row: String) async throws
    func compress(sessionID: String, focus: String) async throws -> String
    /// The bytes of a picture on the server, as a `data:` URL. Nil where there's no way to read one.
    func picture(atPath path: String) async -> String?
    /// Download a file from the server to a temporary file.
    func file(atPath path: String) async throws -> URL
    /// Put a file where the agent can use it. Answers its path on the server.
    func upload(_ file: URL, name: String, sessionID: String) async throws -> String
}

extension HermesTransport {
    public func changes() async -> AsyncStream<Void>? { nil }
    public func picture(atPath path: String) async -> String? { nil }
    public func file(atPath path: String) async throws -> URL { throw HermesError.unsupported(feature: "file downloads", serverVersion: nil) }
    // An API key has no route for these.
    public func upload(_ file: URL, name: String, sessionID: String) async throws -> String { throw HermesError.unsupported(feature: "sending files", serverVersion: nil) }
    public func slashCommands() async throws -> [SlashCommand] { [] }
    public func runSlash(_ line: SlashLine, skill: Bool, sessionID: String) async throws -> SlashOutcome { throw HermesError.unsupported(feature: "slash commands", serverVersion: nil) }
    public func undo(sessionID: String, row: String) async throws { throw HermesError.unsupported(feature: "slash commands", serverVersion: nil) }
    public func compress(sessionID: String, focus: String) async throws -> String { throw HermesError.unsupported(feature: "slash commands", serverVersion: nil) }
    public func listSessions(limit: Int) async throws -> HermesSessionList {
        try await listSessions(limit: limit, offset: 0, source: nil, title: nil)
    }
    public func listConversations(probing sources: Set<String>) async throws
        -> (sessions: [HermesSession], activeSources: Set<String>, failedSources: Set<String>) {
        try await listConversations(probing: sources, perSource: 1000)
    }
    public func scanSources() async throws -> Set<String> { try await scanSources(maxPages: 60) }
    public func messages(sessionID: String, limit: Int) async throws -> HermesClient.MessagePage {
        try await messages(sessionID: sessionID, limit: limit, offset: 0)
    }
    public func routineRuns(of job: HermesJob) async throws -> [HermesSession] {
        try await routineRuns(of: job, want: 24, maxPages: 15)
    }
}

extension HermesClient: HermesTransport {
    public func submitRun(sessionID: String, message: OutgoingMessage, idempotencyKey: String, model: ModelChoice?) async throws -> RunStatus {
        try await submitRun(sessionID: sessionID, message: message.text, idempotencyKey: idempotencyKey, model: model)
    }
}

extension JSONValue {
    /// From what `JSONSerialization` produces.
    init(any value: Any?) {
        switch value {
        case let s as String: self = .string(s)
        case let n as NSNumber: self = CFGetTypeID(n) == CFBooleanGetTypeID() ? .bool(n.boolValue) : .number(n.doubleValue)
        case let o as [String: Any]: self = .object(o.mapValues { JSONValue(any: $0) })
        case let a as [Any]: self = .array(a.map { JSONValue(any: $0) })
        default: self = .null
        }
    }

    subscript(_ key: String) -> JSONValue { if case .object(let o) = self { o[key] ?? .null } else { .null } }
    var intValue: Int? { if case .number(let n) = self { Int(exactly: n.rounded()) } else { nil } }
    var arrayValue: [JSONValue] { if case .array(let a) = self { a } else { [] } }
    var objectValue: [String: JSONValue] { if case .object(let o) = self { o } else { [:] } }
    var anyValue: Any {
        switch self {
        case .string(let s): s
        case .number(let n): Int(exactly: n) ?? n
        case .bool(let b): b
        case .object(let o): o.mapValues(\.anyValue)
        case .array(let a): a.map(\.anyValue)
        case .null: NSNull()
        }
    }
}

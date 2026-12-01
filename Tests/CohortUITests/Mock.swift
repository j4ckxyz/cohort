import Foundation
import HermesKit
import Testing
@testable import CohortUI

/// A mock server from `Scripts/`, on a port of its own.
final class ServerProcess {
    let port: Int
    private let process = Process()
    private let stdin = Pipe()

    init(_ script: String, _ arguments: [String]) async throws {
        let script = URL(filePath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appending(path: "Scripts/" + script)
        let out = Pipe()
        process.executableURL = URL(filePath: "/usr/bin/env")
        process.arguments = ["python3", "-u", script.path] + arguments
        process.standardInput = stdin
        process.standardOutput = out
        process.standardError = FileHandle.nullDevice
        try process.run()
        let handle = out.fileHandleForReading
        let line = await Task.detached {
            var data = Data()
            while !data.contains(UInt8(ascii: "\n")), case let more = handle.availableData, !more.isEmpty { data += more }
            return String(decoding: data, as: UTF8.self)
        }.value
        // Keep draining, or the server blocks on a full pipe.
        handle.readabilityHandler = { if $0.availableData.isEmpty { $0.readabilityHandler = nil } }
        let match = try #require(line.firstMatch(of: /:(\d+)/), "mock server didn't start: \(line)")
        port = try #require(Int(match.1))
    }

    func shutDown() {
        try? stdin.fileHandleForWriting.close()
        process.terminate()
    }
}

/// One `Scripts/mock_hermes_server.py` for the length of a test.
final class Mock {
    private let server: ServerProcess
    var port: Int { server.port }
    /// What the app under test keeps between launches.
    let defaults: UserDefaults
    private let suite = "cohort-tests-\(UUID().uuidString)"
    let secrets = InMemorySecretStore()
    /// Conversations only hold their app weakly.
    private var apps: [AppModel] = []

    static let chat = "20261126_181502_a1b2"      // api_server
    static let discord = "20261126_074500_dd01"   // discord
    static let other = "20261126_190000_md01"     // api_server

    init(_ settings: [String: Any] = [:], arguments: [String] = []) async throws {
        server = try await ServerProcess("mock_hermes_server.py", ["--port", "0", "--no-media", "--with-parent"] + arguments)
        defaults = try #require(UserDefaults(suiteName: suite))
        try await set(settings)
    }

    func shutDown() {
        server.shutDown()
        defaults.removePersistentDomain(forName: suite)
    }

    @discardableResult
    private func call(_ path: String, body: [String: Any]? = nil) async throws -> [String: Any] {
        var request = URLRequest(url: try #require(URL(string: "http://127.0.0.1:\(port)\(path)")))
        if let body {
            request.httpMethod = "POST"
            request.httpBody = try JSONSerialization.data(withJSONObject: body)
        }
        let (data, response) = try await URLSession.shared.data(for: request)
        #expect((response as? HTTPURLResponse)?.statusCode == 200, "\(path): \(String(decoding: data, as: UTF8.self))")
        return try JSONSerialization.jsonObject(with: data) as? [String: Any] ?? [:]
    }

    func set(_ settings: [String: Any]) async throws { try await call("/_mock/set", body: settings) }
    func log(_ key: String) async throws -> [Any] { try await call("/_mock/log")[key] as? [Any] ?? [] }

    /// A message arrives in a chat from somewhere else.
    func say(_ text: String, in session: String, role: String = "assistant") async throws {
        let q = text.addingPercentEncoding(withAllowedCharacters: .alphanumerics)!
        try await call("/_mock/say?profile=default&session=\(session)&role=\(role)&text=\(q)")
    }

    var endpoint: HermesEndpoint { HermesEndpoint(baseURL: URL(string: "http://127.0.0.1:\(port)")!, profile: nil) }

    /// The app, connected, frontmost, and showing `session`.
    func app(showing session: String? = Mock.chat, connect: Bool = true) async throws -> (AppModel, AgentState) {
        // Only this bot: discovering the others would add noise to every test.
        defaults.set(["helix", "sidequest-content", "ops-bot"].map { "\(endpoint.baseURL.absoluteString)|\($0)" }, forKey: "dismissedProfiles")
        let model = AppModel(store: AccountStore(directory: nil), secrets: secrets, defaults: defaults)
        apps.append(model)
        model.isAppActive = { true }
        let agent = model.addAgentUnverified(endpoint: endpoint, apiKey: "mock-default-key-0001")
        if connect { await model.connect(agent) }
        if let session { model.selection = .session(agent: agent.id, id: session) }
        return (model, agent)
    }
}

/// Run `body` against a mock server, and shut it down whatever happens.
func withMock(_ settings: [String: Any] = [:], arguments: [String] = [], _ body: (Mock) async throws -> Void) async throws {
    let mock = try await Mock(settings, arguments: arguments)
    defer { mock.shutDown() }
    try await body(mock)
}

/// Wait for `condition`, failing the test if it doesn't come true.
func eventually(_ what: Comment, within seconds: Double = 12, at location: SourceLocation = #_sourceLocation,
                _ condition: () async throws -> Bool) async throws {
    let deadline = Date().addingTimeInterval(seconds)
    while Date() < deadline {
        if try await condition() { return }
        try await Task.sleep(for: .milliseconds(20))
    }
    Issue.record(what, sourceLocation: location)
    throw CancellationError()
}

extension ConversationState {
    var userTexts: [String] { items.filter { $0.role == .user }.map(\.text) }
    var failure: HermesError? { if case .failed(let e) = phase { e } else { nil } }
    func count(of text: String) -> Int { userTexts.filter { $0 == text }.count }
    /// The turn is over and the transcript has been read back.
    func settled() async throws {
        try await eventually("the turn should end") { !isBusy }
        await sendTask?.value
    }
}

final class FakeNotifier: Notifier {
    var posted: [(id: String, title: String, body: String)] = []
    var badge = 0
    func post(id: String, title: String, body: String, selection: SidebarItem) { posted.append((id, title, body)) }
    func clear(id: String) { posted.removeAll { $0.id == id } }
    func setBadge(_ count: Int) { badge = count }
}

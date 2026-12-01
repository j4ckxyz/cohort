import AppKit
import Foundation
import HermesKit
import Testing
@testable import CohortUI

/// What a test talks to: one `Scripts/mock_hermes_gateway.py` in either dialect or, with
/// COHORT_GATEWAY_URL, COHORT_GATEWAY_USERNAME_FILE and COHORT_GATEWAY_PASSWORD_FILE set, a real
/// gateway you can throw away (see docs/DEVELOPING.md). Never one you use: the tests make bots and chats.
nonisolated enum GatewayKind: String, CaseIterable, Sendable {
    case standalone, webapp, live

    static let env = ProcessInfo.processInfo.environment
    static let all: [GatewayKind] = env["COHORT_GATEWAY_URL"] == nil ? [.standalone, .webapp] : [.live]
}

/// The app, and the gateway it's tested against.
final class Rig {
    let url: String
    let username: String
    let password: String
    let secrets = InMemorySecretStore()
    let directory = FileManager.default.temporaryDirectory.appending(path: "cohort-gateway-\(UUID().uuidString)")
    let defaults: UserDefaults
    private let suite = "cohort-gateway-\(UUID().uuidString)"
    private let server: ServerProcess?
    /// Conversations only hold their app weakly.
    private var apps: [AppModel] = []

    init(_ kind: GatewayKind) async throws {
        defaults = try #require(UserDefaults(suiteName: suite))
        if kind == .live {
            func read(_ name: String) -> String {
                GatewayKind.env[name].flatMap { try? String(contentsOfFile: $0, encoding: .utf8) }?.trimmingCharacters(in: .newlines) ?? ""
            }
            url = GatewayKind.env["COHORT_GATEWAY_URL"] ?? ""
            username = read("COHORT_GATEWAY_USERNAME_FILE")
            password = read("COHORT_GATEWAY_PASSWORD_FILE")
            server = nil
        } else {
            let mock = try await ServerProcess("mock_hermes_gateway.py", ["--port", "0", "--with-parent", "--dialect", kind.rawValue])
            url = "http://127.0.0.1:\(mock.port)"
            username = "admin"
            password = "mock-password"
            server = mock
        }
    }

    func shutDown() {
        server?.shutDown()
        defaults.removePersistentDomain(forName: suite)
        try? FileManager.default.removeItem(at: directory)
    }

    func model() -> AppModel {
        let m = AppModel(store: AccountStore(directory: directory), secrets: secrets, defaults: defaults)
        m.isAppActive = { true }
        apps.append(m)
        return m
    }

    func signedIn() async throws -> (AppModel, AgentState) {
        let m = model()
        return (m, try await signIn(m))
    }

    /// Hermes takes ten sign-ins a minute.
    @discardableResult
    func signIn(_ m: AppModel, at address: String? = nil, password: String? = nil) async throws -> AgentState {
        while true {
            do { return try await m.signIn(address: address ?? url, username: username, password: password ?? self.password) }
            catch HermesError.signInLimited { try await Task.sleep(for: .seconds(5)) }
        }
    }

    /// Another program signed in to the same gateway.
    func otherClient() async throws -> GatewayClient {
        let other = GatewayConnection(baseURL: URL(string: url)!)
        while true {
            do { try await other.signIn(username: username, password: password); break }
            catch HermesError.signInLimited { try await Task.sleep(for: .seconds(5)) }
        }
        return GatewayClient(connection: other, profile: nil)
    }

    func chat(_ m: AppModel, _ a: AgentState) throws -> ConversationState {
        m.startNewChat(in: a)
        return try #require(a.draft)
    }

    func done(_ c: ConversationState, within seconds: Double = 60) async throws {
        try await eventually("the turn should end", within: seconds) { !c.isBusy }
        await c.sendTask?.value
        #expect(c.failure == nil, "\(String(describing: c.failure))")
    }
}

func withGateway(_ kind: GatewayKind, _ body: (Rig) async throws -> Void) async throws {
    let rig = try await Rig(kind)
    defer { rig.shutDown() }
    try await body(rig)
}

@Suite(.serialized) struct GatewayTests {
    @Test(arguments: GatewayKind.all) func signInAddsEveryBotAndSurvivesARelaunch(_ kind: GatewayKind) async throws {
        try await withGateway(kind) { rig in
            let (m, first) = try await rig.signedIn()
            #expect(first.account.endpoint.profile == nil)
            #expect(first.connection == .connected)
            #expect(m.agents.count >= 2)
            #expect(Set(m.agents.compactMap(\.account.signIn?.id)).count == 1)
            for a in m.agents { #expect(a.connection == .connected, "\(a.displayName)") }
            let saved = try #require(rig.secrets.key(for: first.account.signIn!.id))
            #expect(!saved.contains(rig.password))
            let list = try String(contentsOf: rig.directory.appending(path: "agents.json"), encoding: .utf8)
            #expect(!list.contains(rig.password))

            let again = rig.model()
            #expect(again.agents.count == m.agents.count)
            await again.connectAll()
            for a in again.agents { #expect(a.connection == .connected, "\(a.displayName)") }
        }
    }

    @Test(arguments: GatewayKind.all) func wrongPasswordLeavesNothingBehind(_ kind: GatewayKind) async throws {
        try await withGateway(kind) { rig in
            let m = rig.model()
            await #expect(throws: HermesError.signInRejected) { try await rig.signIn(m, password: "nope") }
            #expect(m.agents.isEmpty)
        }
    }

    @Test(arguments: GatewayKind.all) func wrongPasswordDoesNotEndAWorkingSession(_ kind: GatewayKind) async throws {
        try await withGateway(kind) { rig in
            let (m, first) = try await rig.signedIn()
            await #expect(throws: HermesError.signInRejected) { try await rig.signIn(m, password: "nope") }
            await m.connect(first)
            #expect(first.connection == .connected)
        }
    }

    @Test(arguments: GatewayKind.all) func addressOfAPageWorks(_ kind: GatewayKind) async throws {
        try await withGateway(kind) { rig in
            let m = rig.model()
            let a = try await rig.signIn(m, at: rig.url + "/chat")
            #expect(a.connection == .connected)
        }
    }

    @Test(arguments: GatewayKind.all) func botsAddedWithAKeyMoveOver(_ kind: GatewayKind) async throws {
        try await withGateway(kind) { rig in
            let m = rig.model()
            let old = m.addAgentUnverified(endpoint: HermesEndpoint(baseURL: URL(string: "http://127.0.0.1:1")!), apiKey: "k", name: "Mine", pinned: true)
            let first = try await rig.signIn(m)
            #expect(first === old)
            #expect(first.displayName == "Mine" && first.account.pinned)
            #expect(rig.secrets.key(for: old.id) == nil)
            #expect(m.agents.filter { $0.account.endpoint.profile == nil }.count == 1)
        }
    }

    @Test(arguments: GatewayKind.all) func expiredSessionAsksAgainAndCarriesOn(_ kind: GatewayKind) async throws {
        try await withGateway(kind) { rig in
            let (m, first) = try await rig.signedIn()
            let id = first.account.signIn!.id
            rig.secrets.setKey(#"{"hermes_session_at":"gone","hermes_session_rt":"gone"}"#, for: id)
            let again = rig.model()
            await again.connectAll()
            #expect(again.agents.allSatisfy { $0.needsSignIn })
            try await rig.signIn(again)
            #expect(again.agents.count == m.agents.count)
            #expect(again.agents.allSatisfy { $0.connection == .connected })
            #expect(again.agents.first?.account.signIn?.id == id)
        }
    }

    @Test(arguments: GatewayKind.all) func removingTheLastBotSignsOut(_ kind: GatewayKind) async throws {
        try await withGateway(kind) { rig in
            let (m, first) = try await rig.signedIn()
            let id = first.account.signIn!.id
            let saved = try #require(rig.secrets.key(for: id))
            for a in m.agents { m.removeAgent(a) }
            #expect(m.agents.isEmpty)
            #expect(rig.secrets.key(for: id) == nil)
            let cookies = try JSONDecoder().decode([String: String].self, from: Data(saved.utf8))
            let stale = GatewayConnection(baseURL: URL(string: rig.url)!, cookies: cookies)
            try await eventually("the session should end on the server") {
                do { _ = try await GatewayClient(connection: stale, profile: nil).listSessions(limit: 1); return false } catch HermesError.signInExpired { return true }
            }
            // Adding it again brings the bots back.
            try await rig.signIn(m)
            #expect(m.agents.count >= 2)
        }
    }

    @Test func loggingOutLeavesOtherServersAlone() async throws {
        try await withGateway(.webapp) { rig in
            let other = try await ServerProcess("mock_hermes_gateway.py", ["--port", "0", "--with-parent"])
            defer { other.shutDown() }
            let (m, first) = try await rig.signedIn()
            m.rename(first, to: "Mine")
            let second = try await m.signIn(address: "http://127.0.0.1:\(other.port)", username: "admin", password: "mock-password")
            #expect(m.servers.count == 2 && m.servers.allSatisfy { $0.status == .connected && $0.agents.count == 2 })
            #expect(m.selection == .agent(second.id))
            m.selection = .agent(first.id)

            let id = first.account.signIn!.id
            let saved = try #require(rig.secrets.key(for: id))
            m.logOut(of: m.servers[0])
            #expect(m.servers.map(\.id) == [second.account.signIn!.id.uuidString])
            #expect(m.selection?.agentID.uuidString != nil && m.agent(m.selection?.agentID) != nil)
            #expect(rig.secrets.key(for: id) == nil)
            #expect(rig.secrets.key(for: second.account.signIn!.id) != nil)
            let cookies = try JSONDecoder().decode([String: String].self, from: Data(saved.utf8))
            let stale = GatewayConnection(baseURL: URL(string: rig.url)!, cookies: cookies)
            try await eventually("the session should end on the server") {
                do { _ = try await GatewayClient(connection: stale, profile: nil).listSessions(limit: 1); return false } catch HermesError.signInExpired { return true }
            }
            await m.refresh(second)
            #expect(second.connection == .connected)
            #expect(rig.model().agents.map(\.id) == m.agents.map(\.id))

            // Back in, as new.
            let again = try await rig.signIn(m)
            #expect(m.servers.count == 2 && again.displayName != "Mine")
            m.logOut(of: m.servers[0])
            m.logOut(of: m.servers[0])
            #expect(m.agents.isEmpty && m.servers.isEmpty && m.selection == nil)
        }
    }

    @Test(arguments: [GatewayKind.standalone, .webapp]) func loggingOutMidReplyLetsGo(_ kind: GatewayKind) async throws {
        try await withGateway(kind) { rig in
            let (m, a) = try await rig.signedIn()
            let c = try rig.chat(m, a)
            c.draftText = "SLOW"
            c.send()
            try await eventually("the reply should start") { m.isWorking(a) && c.sessionID != nil }
            m.logOut(of: m.servers[0])
            #expect(m.agents.isEmpty)
            try await eventually("the chat should stop following it") { !c.isBusy }
            #expect(!m.isWorking(a) && rig.defaults.data(forKey: "pendingRuns").map { String(decoding: $0, as: UTF8.self) } ?? "[]" == "[]")
            #expect(m.conversation(for: .session(agent: a.id, id: c.sessionID ?? "")) == nil)
        }
    }

    @Test(arguments: [GatewayKind.standalone, .webapp]) func removedBotsCanComeBack(_ kind: GatewayKind) async throws {
        try await withGateway(kind) { rig in
            let (m, _) = try await rig.signedIn()
            let before = Set(m.agents.map(\.account.endpoint))
            m.removeAgent(m.agents[1])
            #expect(m.hiddenBots(on: m.servers[0]) == 1)
            await m.restoreHiddenBots(on: m.servers[0])
            #expect(Set(m.agents.map(\.account.endpoint)) == before)
            #expect(m.hiddenBots(on: m.servers[0]) == 0)
            #expect(m.agents.allSatisfy { $0.connection == .connected })
        }
    }

    @Test(arguments: GatewayKind.all) func showsHowTheServerIsDoing(_ kind: GatewayKind) async throws {
        try await withGateway(kind) { rig in
            let (m, _) = try await rig.signedIn()
            await m.refreshServerStatus()
            let status = try #require(m.status(of: m.servers[0]))
            #expect(status.version?.isEmpty == false && status.releaseDate?.isEmpty == false && status.isRunning != nil)
            m.logOut(of: m.servers[0])
            await m.refreshServerStatus()
            #expect(m.servers.isEmpty)
        }
    }

    @Test(arguments: GatewayKind.all) func sendsAndReceives(_ kind: GatewayKind) async throws {
        try await withGateway(kind) { rig in
            let (m, a) = try await rig.signedIn()
            let c = try rig.chat(m, a)
            c.send("hello there")
            try await rig.done(c)
            #expect(c.userTexts == ["hello there"])
            #expect(c.items.last?.text.trimmingCharacters(in: .whitespaces) == "Echo: hello there")
            c.send("and again")
            try await rig.done(c)
            #expect(c.userTexts == ["hello there", "and again"])
            #expect(c.items.filter { $0.role == .assistant }.count == 2)
            #expect(m.selection == .session(agent: a.id, id: c.sessionID!))
            await m.deleteSession(a, try #require(c.session))
            #expect(m.alert == nil, "\(String(describing: m.alert))")
        }
    }

    @Test(arguments: GatewayKind.all) func sendsPictures(_ kind: GatewayKind) async throws {
        try await withGateway(kind) { rig in
            let (m, a) = try await rig.signedIn()
            let c = try rig.chat(m, a)
            let png = NSImage(size: NSSize(width: 64, height: 64), flipped: false) { r in NSColor.red.setFill(); r.fill(); return true }
            let rep = NSBitmapImageRep(data: png.tiffRepresentation!)!
            let file = rig.directory.appending(path: "red.png")
            try FileManager.default.createDirectory(at: rig.directory, withIntermediateDirectories: true)
            try rep.representation(using: .png, properties: [:])!.write(to: file)
            c.attach([file])
            try await eventually("the picture should be attached") { c.draftAttachments.count == 1 }
            c.draftText = "what is this"
            c.send()
            try await rig.done(c)
            let mine = c.items.filter { $0.role == .user }
            #expect(mine.count == 1, "\(mine.map(\.text))")
            #expect(mine.first?.text == "what is this")
            #expect(mine.first?.media.count == 1, "\(String(describing: mine.first?.media))")
            // It's on the server now, and can be had back from there.
            guard case .serverFile(let path, _)? = mine.first?.media.first else { Issue.record("not a server file"); return }
            let host = a.account.endpoint.displayHost
            await m.media.fetch(path: path, host: host, from: a.client)
            #expect(m.media.capturedFile(path: path, host: host) != nil, "\(path)")
            // The agent attaches it to a reply.
            let fresh = rig.model()
            await fresh.connectAll()
            let a2 = try #require(fresh.agents.first { $0.account.endpoint.profile == nil })
            let c2 = try rig.chat(fresh, a2)
            c2.send("here MEDIA:\(path)")
            try await rig.done(c2)
            #expect(c2.items.last?.media == [.serverFile(path: path, kind: .image)], "\(String(describing: c2.items.last))")
            #expect(fresh.media.capturedFile(path: path, host: host) != nil)
            await fresh.deleteSession(a2, try #require(c2.session))
            await m.deleteSession(a, try #require(c.session))
        }
    }

    @Test(arguments: GatewayKind.all) func asksForApprovalAndAnswers(_ kind: GatewayKind) async throws {
        try await withGateway(kind) { rig in
            let (m, a) = try await rig.signedIn()
            let c = try rig.chat(m, a)
            c.send("APPROVE this")
            try await eventually("a prompt should show", within: 30) { !c.prompts.isEmpty }
            #expect(c.prompts.count == 1)
            #expect(c.prompts[0].kind == .approval)
            c.answer(c.prompts[0], with: "deny")
            try await rig.done(c)
            #expect(c.prompts.isEmpty && c.promptError == nil, "\(c.promptError ?? "")")
            c.send("QUESTION please")
            try await eventually("a question should show", within: 30) { !c.prompts.isEmpty }
            #expect(c.prompts.map(\.kind) == [.clarify])
            c.answer(c.prompts[0], with: "Blue")
            try await rig.done(c)
            #expect(c.items.last?.text.contains("Blue") == true, "\(c.items.last?.text ?? "")")
            await m.deleteSession(a, try #require(c.session))
        }
    }

    @Test(arguments: ["EARLY APPROVE", "EARLY QUESTION"]) func showsAPromptThatArrivesBeforeTheSendIsAnswered(_ text: String) async throws {
        for kind in GatewayKind.all {
            try await withGateway(kind) { rig in
                let (m, a) = try await rig.signedIn()
                let c = try rig.chat(m, a)
                c.send(text)
                try await eventually("a prompt should show", within: 10) { !c.prompts.isEmpty }
                #expect(c.prompts.count == 1)
                c.answer(c.prompts[0], with: c.prompts[0].kind == .approval ? "deny" : "Blue")
                try await rig.done(c)
                #expect(c.prompts.isEmpty && c.promptError == nil, "\(c.promptError ?? "")")
                await m.deleteSession(a, try #require(c.session))
            }
        }
    }

    @Test(arguments: GatewayKind.all) func steersAndStops(_ kind: GatewayKind) async throws {
        try await withGateway(kind) { rig in
            let (m, a) = try await rig.signedIn()
            let c = try rig.chat(m, a)
            c.send("SLOW one two three four five six seven eight nine ten")
            try await eventually("it should start", within: 30) { c.items.last?.role == .assistant && c.items.last?.text.isEmpty == false }
            #expect(c.canSteer)
            c.draftText = "also this"
            c.steer()
            try await eventually("the extra instruction should be taken", within: 10) { c.draftText.isEmpty && c.attachmentError == nil }
            try await Task.sleep(for: .seconds(1))
            c.stop()
            try await eventually("it should stop", within: 20) { !c.isBusy }
            await c.sendTask?.value
            #expect(c.failure == nil)
            c.send("still there")
            try await rig.done(c)
            #expect(c.items.last?.text.contains("still there") == true, "\(c.items.map { "\($0.role) \($0.text)" })")
            await m.deleteSession(a, try #require(c.session))
        }
    }

    @Test(arguments: GatewayKind.all) func picksUpAReplyAfterRelaunch(_ kind: GatewayKind) async throws {
        try await withGateway(kind) { rig in
            let (m, a) = try await rig.signedIn()
            let c = try rig.chat(m, a)
            c.send("SLOW a b c d e f g h")
            try await eventually("it should start", within: 30) { c.items.last?.role == .assistant && c.items.last?.text.isEmpty == false }
            let id = try #require(c.sessionID)
            // Quit without a goodbye: a second copy of the app starts from what's saved.
            await (a.client as! GatewayClient).connection.close()
            let m2 = rig.model()
            await m2.connectAll()
            let a2 = try #require(m2.agents.first { $0.account.endpoint.profile == nil })
            let c2 = try #require(m2.conversation(for: .session(agent: a2.id, id: id)))
            await c2.opened()
            try await eventually("the reply should finish", within: 40) { !c2.isBusy }
            await c2.sendTask?.value
            #expect(c2.failure == nil)
            #expect(c2.userTexts == ["SLOW a b c d e f g h"])
            #expect(c2.items.last?.text.contains("g h") == true, "\(c2.items.map(\.text))")
            try await eventually("the first copy should settle", within: 40) { !c.isBusy }
            if let s = c2.session { await m2.deleteSession(a2, s) }
        }
    }

    @Test(arguments: GatewayKind.all) func hearsAboutChangesElsewhere(_ kind: GatewayKind) async throws {
        try await withGateway(kind) { rig in
            let (m, a) = try await rig.signedIn()
            let c = try rig.chat(m, a)
            c.send("first")
            try await rig.done(c)
            m.start()
            let client = try await rig.otherClient()
            try await Task.sleep(for: .seconds(2))
            _ = try await client.submitRun(sessionID: c.sessionID!, message: OutgoingMessage(text: "from elsewhere"), idempotencyKey: UUID().uuidString, model: nil)
            try await eventually("the open chat should show it", within: 20) { c.userTexts.contains("from elsewhere") && c.items.last?.text.contains("Echo: from elsewhere") == true }
            await m.deleteSession(a, try #require(c.session))
        }
    }

    @Test(arguments: GatewayKind.all) func makesABotAndTalksToIt(_ kind: GatewayKind) async throws {
        try await withGateway(kind) { rig in
            let (m, a) = try await rig.signedIn()
            let name = "Lab \(UUID().uuidString.prefix(4).lowercased())"
            try await m.startCreatingBot(displayName: name, purpose: "Testing", on: a)
            let bot = try #require(m.agents.first { $0.displayName == name })
            #expect(bot.connection == .connected, "\(bot.connection)")
            #expect(m.pendingBots.isEmpty)
            let c = try rig.chat(m, bot)
            c.send("hi bot")
            try await rig.done(c)
            #expect(c.items.last?.text.contains("hi bot") == true)
            #expect(!a.allSessions.contains { $0.id == c.sessionID })
            await #expect(throws: HermesError.self) { try await m.startCreatingBot(displayName: name, purpose: "", on: a) }
        }
    }

    /// COHORT_GATEWAY_RESTART restarts the server, and returns when it answers again.
    @Test(.enabled(if: GatewayKind.env["COHORT_GATEWAY_RESTART"] != nil), arguments: GatewayKind.all) func survivesAServerRestart(_ kind: GatewayKind) async throws {
        try await withGateway(kind) { rig in
            let (m, a) = try await rig.signedIn()
            let c = try rig.chat(m, a)
            c.send("SLOW one two three four five six seven eight nine ten")
            try await eventually("it should start", within: 30) { c.items.last?.role == .assistant && c.items.last?.text.isEmpty == false }
            let script = Process()
            script.executableURL = URL(filePath: "/bin/sh")
            script.arguments = ["-c", GatewayKind.env["COHORT_GATEWAY_RESTART"]!]
            try script.run()
            await Task.detached { script.waitUntilExit() }.value
            try await eventually("the turn should end", within: 90) { !c.isBusy }
            await c.sendTask?.value
            print("after the restart:", c.failure as Any, c.items.map { "\($0.role): \($0.text)" })
            #expect(c.userTexts.first == "SLOW one two three four five six seven eight nine ten")
            if c.failure == .runUnknown { await c.continueAfterUnknownRun() }
            c.send("still there")
            try await rig.done(c)
            #expect(c.items.last?.text.contains("still there") == true, "\(c.items.map { "\($0.role) \($0.text)" })")
        }
    }

    @Test(arguments: GatewayKind.all) func discordChatsTakeReplies(_ kind: GatewayKind) async throws {
        try await withGateway(kind) { rig in
            let (m, a) = try await rig.signedIn()
            let s = try #require(a.conversations.first { $0.source == "discord" }, "the lab needs a Discord chat")
            let c = try #require(m.conversation(for: .session(agent: a.id, id: s.id)))
            await c.opened()
            #expect(!c.isReadOnly)
            let text = "reply \(UUID().uuidString.prefix(4))"
            c.send(text)
            try await rig.done(c)
            #expect(c.count(of: text) == 1)
            #expect(c.items.last?.text.contains(text) == true)
        }
    }

    @Test(arguments: GatewayKind.all) func editsChats(_ kind: GatewayKind) async throws {
        try await withGateway(kind) { rig in
            let (m, a) = try await rig.signedIn()
            let c = try rig.chat(m, a)
            c.send("to be edited")
            try await rig.done(c)
            let id = try #require(c.sessionID)
            @MainActor func row() -> HermesSession? { a.allSessions.first { $0.id == id } }
            await m.renameSession(a, try #require(row()), to: "Renamed \(id.suffix(4))")
            await m.togglePin(a, try #require(row()))
            await m.refresh(a)
            #expect(row()?.title == "Renamed \(id.suffix(4))")
            #expect(row()?.pinned == true)
            await m.archiveSession(a, try #require(row()))
            await m.refresh(a)
            #expect(row() == nil)
            #expect(m.alert == nil, "\(String(describing: m.alert))")
        }
    }

    @Test(arguments: GatewayKind.all) func routines(_ kind: GatewayKind) async throws {
        try await withGateway(kind) { rig in
            let (m, a) = try await rig.signedIn()
            let name = "Lab routine \(UUID().uuidString.prefix(4))"
            @MainActor func job() -> HermesJob? { a.jobs.first { $0.name?.hasPrefix(name) == true } }
            try await m.saveRoutine(a, nil, name: name, schedule: "every 2h", prompt: "say hi", deliver: "local")
            try await m.saveRoutine(a, job(), name: name + " 2", schedule: "every 2h", prompt: "say hello", deliver: "local")
            #expect(job()?.name == name + " 2" && job()?.prompt == "say hello")
            try await a.client.pauseJob(try #require(job()).id)
            await m.refreshJobs(a)
            #expect(job()?.isPaused == true)
            try await a.client.deleteJob(try #require(job()).id)
            await m.refreshJobs(a)
            #expect(job() == nil)
        }
    }

    @Test(arguments: GatewayKind.all) func showsModelsSkillsAndTools(_ kind: GatewayKind) async throws {
        try await withGateway(kind) { rig in
            let (m, a) = try await rig.signedIn()
            await m.loadModelOptions(a)
            await m.loadSkills(a)
            #expect(a.modelOptions?.providers.isEmpty == false)
            #expect(a.skills?.isEmpty == false && a.skills?.contains { $0.name == "off" } == false)
            #expect(a.toolsets?.isEmpty == false)
        }
    }

    @Test(arguments: [GatewayKind.standalone, .webapp]) func parkedBotsStayOut(_ kind: GatewayKind) async throws {
        try await withGateway(kind) { rig in
            let (m, _) = try await rig.signedIn()
            #expect(m.agents.map { $0.account.endpoint.profile ?? "default" } == ["default", "second"])
        }
    }

    @Test func anotherServerOnTheSameMachineKeepsItsKey() async throws {
        try await withMock { mock in
            let (m, old) = try await mock.app()
            let gateway = try await ServerProcess("mock_hermes_gateway.py", ["--port", "0", "--with-parent"])
            defer { gateway.shutDown() }
            let first = try await m.signIn(address: "http://127.0.0.1:\(gateway.port)", username: "admin", password: "mock-password")
            #expect(first !== old)
            #expect(old.account.signIn == nil && mock.secrets.key(for: old.id) == "mock-default-key-0001")
        }
    }

    @Test func theOtherKindOfAddressIsExplained() async throws {
        try await withMock { mock in
            let m = AppModel(store: AccountStore(directory: nil), secrets: mock.secrets, defaults: mock.defaults)
            await #expect(throws: HermesError.apiServerNotGateway) {
                try await m.signIn(address: mock.endpoint.baseURL.absoluteString, username: "admin", password: "x")
            }
            #expect(m.agents.isEmpty)
        }
    }

    @Test(arguments: [GatewayKind.standalone, .webapp]) func aPassingRefusalDoesNotSignYouOut(_ kind: GatewayKind) async throws {
        try await withGateway(kind) { rig in
            let (m, a) = try await rig.signedIn()
            func refuse(_ n: Int) async throws {
                var r = URLRequest(url: URL(string: rig.url + "/_mock/set")!)
                r.httpMethod = "POST"
                r.httpBody = try JSONSerialization.data(withJSONObject: ["refuse": n])
                _ = try await URLSession.shared.data(for: r)
            }
            let saved = rig.secrets.key(for: a.account.signIn!.id)
            try await refuse(1)
            await m.refresh(a)
            #expect(a.connection == .connected)
            // A longer one shows, and ends without the password.
            try await refuse(1_000)
            await m.refresh(a)
            #expect(a.needsSignIn)
            #expect(rig.secrets.key(for: a.account.signIn!.id) == saved)
            try await refuse(0)
            await m.refresh(a)
            #expect(a.connection == .connected)
        }
    }

    /// The gateway restarts after giving a ticket for the live connection and before it's used.
    @Test(arguments: [GatewayKind.standalone, .webapp]) func aRestartWhileConnectingIsNotARefusal(_ kind: GatewayKind) async throws {
        try await withGateway(kind) { rig in
            func set(_ values: [String: Int]) async throws {
                var r = URLRequest(url: URL(string: rig.url + "/_mock/set")!)
                r.httpMethod = "POST"
                r.httpBody = try JSONSerialization.data(withJSONObject: values)
                _ = try await URLSession.shared.data(for: r)
            }
            func connect() async throws {
                let c = GatewayConnection(baseURL: URL(string: rig.url)!)
                try await c.signIn(username: "admin", password: "mock-password")
                defer { Task { await c.close() } }
                _ = try await c.profiles()
            }
            try await set(["lose_tickets": 1])
            try await connect()
            // A server that always says no is still reported as one.
            try await set(["lose_tickets": 1_000])
            await #expect(throws: HermesError.forbidden("The gateway refused the live connection (HTTP 403).")) { try await connect() }
        }
    }

    @Test(arguments: GatewayKind.all) func sessionEndedElsewhereAsksForThePassword(_ kind: GatewayKind) async throws {
        try await withGateway(kind) { rig in
            let (m, a) = try await rig.signedIn()
            let c = try rig.chat(m, a)
            c.draftText = "not lost"
            let saved = try #require(rig.secrets.key(for: a.account.signIn!.id))
            let stale = GatewayConnection(baseURL: URL(string: rig.url)!, cookies: try JSONDecoder().decode([String: String].self, from: Data(saved.utf8)))
            await stale.signOut()
            await m.refresh(a)
            #expect(a.needsSignIn)
            try await rig.signIn(m)
            #expect(a.connection == .connected)
            #expect(a.draft === c && c.draftText == "not lost")
            c.send()
            try await rig.done(c)
        }
    }
}

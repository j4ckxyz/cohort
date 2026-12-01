import Foundation
import HermesKit
import Testing
@testable import CohortUI

/// Numbers refer to the bugs in TODO.md.
@Suite struct AppModelTests {
    @Test func agentRowKeepsItsChatWhenAnotherGetsAMessage() async throws {   // 4
        try await withMock { mock in
            let (model, agent) = try await mock.app(showing: nil)
            model.selection = .agent(agent.id)
            let shown = try #require(model.conversation(for: model.selection))
            #expect(shown.sessionID == Mock.chat)
            try await mock.say("ping from elsewhere", in: Mock.other)
            await model.poll(agent)
            #expect(agent.latest?.id == Mock.other)
            #expect(model.conversation(for: model.selection) === shown)
            // Choosing the row afresh shows the latest again.
            model.selection = .session(agent: agent.id, id: Mock.discord)
            model.selection = .agent(agent.id)
            #expect(model.conversation(for: model.selection)?.sessionID == Mock.other)
        }
    }

    @Test(arguments: [true, false]) func openChatSyncsWhicheverRefreshSeesItFirst(full: Bool) async throws {   // 8
        try await withMock { mock in
            let (model, agent) = try await mock.app()
            let c = try #require(model.conversation(for: model.selection))
            await c.opened()
            try await mock.say("news from discord", in: Mock.chat)
            if full { await model.refresh(agent) } else { await model.poll(agent) }
            #expect(c.items.last?.text == "news from discord")
        }
    }

    @Test func refreshNoticesWorkDoneElsewhere() async throws {   // 8
        try await withMock { mock in
            let (model, agent) = try await mock.app()
            try await mock.say("do this", in: Mock.discord, role: "user")
            await model.refresh(agent)
            #expect(model.isWorking(agent, session: Mock.discord))
        }
    }

    @Test func lockedBotStaysLockedWhileRetrying() async throws {   // 9
        try await withMock { mock in
            let model = AppModel(store: AccountStore(directory: nil), secrets: InMemorySecretStore(), defaults: mock.defaults)
            let agent = model.addAgentUnverified(endpoint: HermesEndpoint(baseURL: mock.endpoint.baseURL, profile: "ops-bot"), apiKey: "")
            await model.connect(agent)
            #expect(agent.needsKey)
            try await mock.set(["slow": 0.5])
            let retry = Task { await model.refreshAll() }
            try await Task.sleep(for: .milliseconds(250))
            #expect(agent.attempt == 2)
            #expect(agent.needsKey, "the key field must not be replaced while retrying")
            await retry.value
            #expect(agent.needsKey)
        }
    }

    @Test func pendingRunSurvivesLaunchingOffline() async throws {   // 11
        try await withMock(["hold_run": true]) { mock in
            let (first, agent) = try await mock.app()
            let c = try #require(first.conversation(for: first.selection))
            await c.opened()
            c.send("long job")
            try await eventually("the run should start") { c.runID != nil }

            // A second launch with the same saved state, and no server to be found.
            try await mock.set(["offline": true])
            let model = AppModel(store: AccountStore(directory: nil), secrets: mock.secrets, defaults: mock.defaults)
            let again = AgentState(account: agent.account, apiKey: "mock-default-key-0001")
            model.agents = [again]
            await model.connectAll()
            #expect(again.server == nil)
            try await mock.set(["offline": false])
            await model.connectAll()
            let resumed = try #require(model.conversation(for: .session(agent: again.id, id: Mock.chat)))
            try await eventually("the run should be followed again") { resumed.runID == c.runID && resumed.runID != nil }
            #expect(resumed.count(of: "long job") == 1)
            try await mock.set(["hold_run": false])
            try await resumed.settled()
            #expect(resumed.failure == nil && resumed.count(of: "long job") == 1)
        }
    }

    @Test func failedStatusCheckDoesNotEndAPendingRun() async throws {   // 11
        try await withMock(["hold_run": true]) { mock in
            let (first, agent) = try await mock.app()
            let c = try #require(first.conversation(for: first.selection))
            await c.opened()
            c.send("long job")
            try await eventually("the run should start") { c.runID != nil }
            try await mock.set(["run_status_error": 503])
            let model = AppModel(store: AccountStore(directory: nil), secrets: mock.secrets, defaults: mock.defaults)
            let again = AgentState(account: agent.account, apiKey: "mock-default-key-0001")
            model.agents = [again]
            await model.connectAll()
            let resumed = try #require(model.conversation(for: .session(agent: again.id, id: Mock.chat)))
            try await eventually("the run should be followed") { resumed.runID != nil }
            #expect(resumed.isBusy)
            try await mock.set(["run_status_error": 0, "hold_run": false])
            try await resumed.settled()
            #expect(resumed.failure == nil)
        }
    }

    @Test func replyInAnotherChatIsUnreadUntilOpened() async throws {   // 12
        try await withMock(["hold_run": true]) { mock in
            let (model, agent) = try await mock.app()
            let notifier = FakeNotifier()
            model.notifier = notifier
            let c = try #require(model.conversation(for: model.selection))
            await c.opened()
            c.send("take your time")
            try await eventually("the run should start") { c.runID != nil }
            model.selection = .session(agent: agent.id, id: Mock.other)
            try await Task.sleep(for: .seconds(2))   // unread is judged to the second
            try await mock.set(["hold_run": false])
            try await c.settled()
            try await eventually("the dot should show") {
                agent.allSessions.first { $0.id == Mock.chat }.map { model.isUnread(agent, $0) } == true
            }
            try await eventually("a notification should be posted") { notifier.posted.count == 1 }
            #expect(notifier.posted[0].body.contains("You said"))
            #expect(notifier.badge == 1)
            model.selection = .session(agent: agent.id, id: Mock.chat)
            await c.opened()
            #expect(agent.allSessions.first { $0.id == Mock.chat }.map { model.isUnread(agent, $0) } == false)
            #expect(notifier.posted.isEmpty && notifier.badge == 0)
        }
    }

    @Test func nothingIsReadWhileCohortIsInTheBackground() async throws {   // 12
        try await withMock { mock in
            let (model, agent) = try await mock.app()
            let notifier = FakeNotifier()
            model.notifier = notifier
            let c = try #require(model.conversation(for: model.selection))
            await c.opened()
            model.isAppActive = { false }
            model.appearance.hidePersonalInfo = true
            try await Task.sleep(for: .seconds(2))
            try await mock.say("secret plans", in: Mock.chat)
            await model.poll(agent)
            let unread = { agent.allSessions.first { $0.id == Mock.chat }.map { model.isUnread(agent, $0) } }
            #expect(unread() == true)
            #expect(notifier.posted.count == 1)
            #expect(notifier.posted.first?.body == "New message")
            model.isAppActive = { true }
            model.becameActive()
            #expect(unread() == false)
        }
    }

    @Test func messagesReadOnScreenDoNotNotify() async throws {
        try await withMock { mock in
            let (model, agent) = try await mock.app()
            let notifier = FakeNotifier()
            model.notifier = notifier
            await model.conversation(for: model.selection)?.opened()
            try await mock.say("hello", in: Mock.chat)
            await model.poll(agent)
            #expect(notifier.posted.isEmpty && notifier.badge == 0)
        }
    }

    @Test(arguments: [true, false]) func chatDeletedDuringARefreshStaysDeleted(full: Bool) async throws {   // 13
        try await withMock { mock in
            let (model, agent) = try await mock.app(showing: Mock.other)
            let session = try #require(agent.allSessions.first { $0.id == Mock.chat })
            try await mock.set(["slow_sessions": 0.6])
            let refresh = Task { if full { await model.refresh(agent) } else { await model.poll(agent) } }
            try await Task.sleep(for: .milliseconds(250))
            await model.deleteSession(agent, session)
            #expect(!agent.allSessions.contains { $0.id == Mock.chat })
            await refresh.value
            #expect(!agent.allSessions.contains { $0.id == Mock.chat })
            #expect(model.alert == nil)
        }
    }

    @Test func onePlatformFailingToListDoesNotTakeTheBotOffline() async throws {   // 21
        try await withMock { mock in
            let (model, agent) = try await mock.app()
            let before = Set(agent.allSessions.map(\.id))
            try await mock.set(["fail_source": "discord"])
            await model.refresh(agent)
            #expect(agent.connection == .connected)
            #expect(Set(agent.allSessions.map(\.id)) == before)
            #expect(agent.activeSources?.contains("discord") == true)
        }
    }

    @Test func unreadableAgentListIsKept() throws {   // 22
        let dir = FileManager.default.temporaryDirectory.appending(path: "cohort-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = AccountStore(directory: dir)
        let file = dir.appending(path: "agents.json")
        let good = AgentAccount(endpoint: HermesEndpoint(baseURL: URL(string: "http://a.example")!, profile: nil))
        store.saveAccounts([good])
        #expect(store.loadAccounts().map(\.id) == [good.id] && store.loadProblem == nil)

        // One bad entry: the rest load, and the original is kept.
        var list = try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [Any])
        list.append(["id": "nonsense"])
        let damaged = try JSONSerialization.data(withJSONObject: list)
        try damaged.write(to: file)
        #expect(store.loadAccounts().map(\.id) == [good.id])
        #expect(store.loadProblem != nil)
        store.saveAccounts([])
        let backups = try FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)
            .filter { $0.lastPathComponent.hasPrefix("agents-unreadable-") }
        #expect(try backups.map { try Data(contentsOf: $0) } == [damaged])

        // Can't be opened at all: nothing is written over it.
        try Data("not json".utf8).write(to: file)
        try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: file.path)
        #expect(store.loadAccounts().isEmpty)
        store.saveAccounts([good])
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
        #expect(try String(contentsOf: file, encoding: .utf8) == "not json")
    }

    @Test func newChatKeepsAnUnsentDraft() async throws {   // 23
        try await withMock { mock in
            let (model, agent) = try await mock.app()
            model.startNewChat(in: agent)
            let draft = try #require(model.conversation(for: model.selection))
            draft.draftText = "half a thought"
            model.selection = .session(agent: agent.id, id: Mock.other)
            model.startNewChat(in: agent)
            #expect(model.conversation(for: model.selection) === draft)
            #expect(draft.draftText == "half a thought")
        }
    }

    @Test func webMediaAndLinkIconsAreOffUnlessChosen() throws {
        let suite = "cohort-tests-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let fresh = AppearanceSettings(defaults: defaults, directory: nil)
        #expect(!fresh.loadWebMedia && !fresh.showLinkIcons)
        fresh.loadWebMedia = true
        #expect(AppearanceSettings(defaults: defaults, directory: nil).loadWebMedia)
    }

    @Test func chatsCanBeRenamedAndPinned() async throws {
        try await withMock { mock in
            let (model, agent) = try await mock.app()
            let session = { agent.allSessions.first { $0.id == Mock.discord }! }
            await model.renameSession(agent, session(), to: " Surf ")
            await model.togglePin(agent, session())
            await model.refresh(agent)
            #expect(session().title == "Surf" && session().pinned == true)
            #expect(agent.listedConversations.first?.id == Mock.discord)
            #expect(agent.latest?.id != Mock.discord, "pinning doesn't change which chat is latest")
            await model.renameSession(agent, session(), to: "Grocery list")
            #expect(model.alert != nil && session().title == "Surf")
            await model.togglePin(agent, session())
            #expect(session().pinned == false)
        }
    }

    @Test func routinesCanBeCreatedChangedAndDeleted() async throws {
        try await withMock { mock in
            let (model, agent) = try await mock.app()
            try await model.saveRoutine(agent, nil, name: "Tides", schedule: "0 7 * * *", prompt: "High tide times", deliver: "")
            let job = try #require(agent.jobs.first { $0.name == "Tides" })
            #expect(job.deliver == "local")
            await #expect(throws: HermesError.self) {
                try await model.saveRoutine(agent, nil, name: "Bad", schedule: "whenever", prompt: "x", deliver: "local")
            }
            try await model.saveRoutine(agent, job, name: "Tide times", schedule: "0 7 * * *", prompt: "High tide times", deliver: "local")
            #expect(agent.jobs.contains { $0.id == job.id && $0.name == "Tide times" })
            let change = try #require(try await mock.log("jobs").last as? [String: String])
            #expect(change == ["name": "Tide times"], "only what changed is sent")
            try await agent.client.deleteJob(job.id)
            await model.refreshJobs(agent)
            #expect(!agent.jobs.contains { $0.id == job.id })
        }
    }

    @Test func skillsToolsetsAndUsageLoad() async throws {
        try await withMock { mock in
            let (model, agent) = try await mock.app()
            await model.loadSkills(agent)
            #expect(agent.skills?.count == 3 && agent.toolsets?.count == 3)
            let session = try #require(agent.allSessions.first { $0.id == Mock.chat })
            #expect(session.input_tokens == 14_400 && session.cost?.isEstimate == true)
        }
    }
}

@Suite struct MarkdownTests {
    @Test func codeAndTablesAreSplitOut() {
        let blocks = MarkdownBlock.parse("""
        Before:

        ```swift
        let x = "a | b"
        ```
        | Name | Cost |
        |:-----|-----:|
        | `a|b` | 1 |
        | two |
        After
        """)
        #expect(blocks == [
            .text("Before:"),
            .code(language: "swift", text: "let x = \"a | b\""),
            .table(header: ["Name", "Cost"], alignments: [.leading, .trailing], rows: [["`a|b`", "1"], ["two", ""]]),
            .text("After"),
        ])
    }

    @Test(arguments: ["plain text", "a | b", "one\n- two\n- three", "use ```x``` inline", "a\n---\nb"])
    func everythingElseIsText(text: String) { #expect(MarkdownBlock.parse(text) == [.text(text)]) }

    @Test func unfinishedCodeBlockShowsWhileStreaming() {
        #expect(MarkdownBlock.parse("```\nhalf") == [.code(language: nil, text: "half")])
    }

    @Test func highlighting() {
        func kinds(_ code: String, _ lang: String?) -> [String] {
            SyntaxHighlighter.tokens(in: code, language: lang).map { "\($0.kind):\(code[$0.range])" }
        }
        #expect(kinds("let n = 42 // hi", "swift") == ["keyword:let", "number:42", "comment:// hi"])
        #expect(kinds("x = 'it' # note", "python") == ["string:'it'", "comment:# note"])
        #expect(kinds("curl https://a.b/c", "bash").isEmpty)
        #expect(kinds("\"unterminated", "js") == ["string:\"unterminated"])
        #expect(kinds("ends with \\\"\\", "js").isEmpty == false)
    }
}

@Suite(.serialized) struct SettingsTests {
    @Test func windowFollowsApplesRulesForSettings() throws {
        let suite = "cohort-settings-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let model = AppModel(store: AccountStore(directory: nil), secrets: InMemorySecretStore(), defaults: defaults)
        SettingsNavigation.shared.selectedTab = .servers
        let controller = SettingsWindowController(model: model)
        let window = try #require(controller.window)
        window.layoutIfNeeded()
        #expect(window.title == "Servers")
        #expect(window.standardWindowButton(.closeButton)?.isEnabled == true)
        #expect(window.standardWindowButton(.miniaturizeButton)?.isEnabled != true)
        #expect(window.standardWindowButton(.zoomButton)?.isEnabled != true)
        #expect(window.frame.width == 720)
        #expect(SettingsTab.allCases.allSatisfy { $0.title.isEmpty == false })
    }

    @Test func removingAKeyServerForgetsItsKeys() async throws {
        try await withMock { mock in
            let (m, a) = try await mock.app()
            let ids = m.agents.map(\.id)
            #expect(m.servers.count == 1 && m.servers[0].signIn == nil)
            m.logOut(of: m.servers[0])
            #expect(m.agents.isEmpty && m.servers.isEmpty)
            #expect(ids.allSatisfy { mock.secrets.key(for: $0) == nil })
            // Adding it again works.
            let again = try await m.addAgent(address: a.account.endpoint.baseURL.absoluteString, profile: nil, apiKey: "mock-default-key-0001")
            #expect(again.connection == .connected)
        }
    }

    @Test func shortServerNames() {
        func name(_ s: String) -> String { HermesServer(id: s, baseURL: URL(string: s)!, signIn: nil, agents: []).shortName }
        #expect(name("https://my-server.tailnet.ts.net") == "my-server")
        #expect(name("https://my-server.tailnet.ts.net:9443") == "my-server.tailnet.ts.net:9443")
        #expect(name("http://100.64.0.1") == "100.64.0.1")
        #expect(name("http://localhost") == "localhost")
    }
}

import AppKit
import Foundation
import HermesKit
import SwiftUI
import Testing
@testable import CohortUI

/// What every view in `window` that sets itself a smallest or largest size says it is: the columns of a
/// split view do, from what they show. Rows of lists come and go, so those aren't looked into.
private func sizeLimits(in window: NSWindow) async throws -> [String] {
    // What's on screen follows the model a moment later.
    for _ in 0..<3 {
        try await Task.sleep(for: .milliseconds(150))
        window.contentView?.layoutSubtreeIfNeeded()
    }
    var found: [String] = []
    func walk(_ view: NSView) {
        let own = view.constraints.filter {
            $0.firstItem === view && $0.secondItem == nil && $0.relation != .equal && [.width, .height].contains($0.firstAttribute)
        }
        if !own.isEmpty {
            found.append(own.map {
                "\($0.firstAttribute == .width ? "width" : "height") \($0.relation == .greaterThanOrEqual ? "≥" : "≤") \(Int($0.constant))"
            }.sorted().joined(separator: ", "))
        }
        if view is NSTableView { return }
        view.subviews.forEach(walk)
    }
    window.contentView.map(walk)
    return found
}

private func scrollView(in view: NSView) -> NSScrollView? {
    (view as? NSScrollView) ?? view.subviews.lazy.compactMap(scrollView).first
}

private func window<Content: View>(_ size: CGSize, _ content: Content) -> NSWindow {
    let window = NSWindow(contentRect: NSRect(origin: .zero, size: size), styleMask: [.titled, .resizable, .fullSizeContentView],
                          backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false
    window.contentView = NSHostingView(rootView: content)
    return window
}

/// The windows staying up, whatever the bots in them are doing.
@Suite struct StabilityTests {
    /// AppKit ends the app when a window lays out more times in one frame than it has views, unless told not to.
    @Test func aLayoutThatWontSettleIsNotFatal() {
        Stability.install()
        #expect(UserDefaults.standard.object(forKey: Stability.layoutLimitIsFatal) as? Bool == false)
    }

    /// A column whose limits follow its content makes the window lay out again each time the content changes:
    /// with a bot that can't connect that happened at launch, round after round, until AppKit ended the app.
    @Test func columnsKeepTheirLimitsWhateverTheyShow() async throws {
        try await withMock { mock in
            let (model, agent) = try await mock.app(showing: nil, connect: false)
            let nowhere = HermesEndpoint(baseURL: try #require(URL(string: "http://127.0.0.1:1")), profile: nil)
            let dead = model.addAgentUnverified(endpoint: nowhere, apiKey: "no-such-server")
            model.showInspector = true
            let window = window(CGSize(width: 1180, height: 760), RootView().environment(model))
            defer {
                window.contentView = nil
                window.close()
            }

            model.selection = nil
            let limits = try await sizeLimits(in: window)
            // The main column, the sidebar and the inspector, at the least.
            try #require(limits.count >= 3, "the window's columns should each say how small they can be: \(limits)")

            model.selection = .agent(agent.id)
            #expect(try await sizeLimits(in: window) == limits, "connecting")

            await model.connect(dead)
            try #require(dead.connection.error != nil)
            model.selection = .agent(dead.id)
            #expect(try await sizeLimits(in: window) == limits, "can't connect")

            dead.connection = .failed(.signInExpired)
            #expect(try await sizeLimits(in: window) == limits, "signed out")

            dead.connection = .failed(.unauthorized(profileScoped: true))
            #expect(try await sizeLimits(in: window) == limits, "needs a key")

            await model.connect(agent)
            model.selection = .session(agent: agent.id, id: Mock.chat)
            await model.conversation(for: model.selection)?.opened()
            #expect(try await sizeLimits(in: window) == limits, "a chat")
        }
    }

    /// These screens are a fixed height, and the window can be made shorter than that.
    @Test(arguments: [true, false]) func aScreenTooTallForTheWindowScrolls(short: Bool) async throws {
        try await withMock { mock in
            let (model, agent) = try await mock.app(showing: nil, connect: false)
            agent.connection = .failed(.unauthorized(profileScoped: true))
            let size = CGSize(width: 640, height: short ? 220 : 900)
            let window = window(size, NeedsKeyView(agent: agent).environment(model).frame(width: size.width, height: size.height))
            defer {
                window.contentView = nil
                window.close()
            }
            try await eventually(short ? "all of it should be within reach by scrolling" : "there should be nothing to scroll") {
                window.contentView?.layoutSubtreeIfNeeded()
                guard let scroll = window.contentView.flatMap(scrollView), let all = scroll.documentView?.frame.height, all > 0 else { return false }
                let shown = scroll.contentView.bounds.height
                return short ? all > shown + 50 : all <= shown + 1
            }
        }
    }

    /// AppKit asks a colour that differs by appearance which it is from whichever thread is drawing.
    @Test func coloursCanBeAskedForFromAnyThread() async {
        let colours = [Color.chatBackground, .receivedBubble, .receivedBubbleOnWallpaper].map { NSColor($0) }
        let parts = await Task.detached { colours.map { $0.usingColorSpace(.sRGB)?.alphaComponent } }.value
        #expect(parts == [1, 1, 1])
    }

    /// `swift run` and the tests have no app bundle to post notifications for, and the system raises an exception when asked.
    @Test func noNotificationsWithoutAnApp() {
        #expect(SystemNotifier(open: { _ in }) == nil)
    }

    /// The app can come back without its main window, and then has no way of its own to open it.
    @Test func theDockIconOpensAWindowEitherWay() throws {
        let suite = "cohort-tests-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let model = AppModel(store: AccountStore(directory: nil), secrets: InMemorySecretStore(), defaults: defaults)
        var opened = 0
        #expect(model.dockIconClicked(hasVisibleWindows: false), "left to the system until the window has been up once")
        model.showMainWindow = { opened += 1 }
        model.canShowMainWindow = true
        #expect(!model.dockIconClicked(hasVisibleWindows: false))
        #expect(opened == 1)
        #expect(model.dockIconClicked(hasVisibleWindows: true))
        #expect(opened == 1)
    }

    @Test func aMenuNeverHoldsTwoRowsAlike() {
        let menu = SlashMenu()
        menu.update("/model ", [SlashCommand(name: "model", detail: "Choose the model for this chat", hint: "<model>", options: ["gpt", "claude", "gpt"], kind: .app)])
        #expect(menu.suggestions.count == Set(menu.suggestions.map(\.id)).count)
        #expect(menu.suggestions.count >= 2)
    }

    // MARK: What servers and web pages send

    @Test func tokenCountsTooLargeToAdd() throws {
        let rows = try JSONDecoder().decode(HermesSessionList.self, from: Data(#"{"data":[{"id":"a","input_tokens":9223372036854775807,"output_tokens":9223372036854775807},{"id":"b"}]}"#.utf8)).data
        #expect(rows.map(\.agentUsage) == [true, false])
    }

    /// Two rows with one id leave a list unsure which is which.
    @Test func everyRowHasAnIdOfItsOwn() throws {
        let json = #"{"data":[{"id":7,"role":"user","content":"hello"},{"id":7,"role":"user","content":"hello"},{"role":"assistant","content":"ok"},{"role":"assistant","content":"ok"}]}"#
        let items = ConversationState.items(from: try JSONDecoder().decode(HermesMessageList.self, from: Data(json.utf8)).data)
        #expect(items.count == 4)
        #expect(Set(items.map(\.id)).count == 4)
        #expect(items.map(\.text) == ["hello", "hello", "ok", "ok"])
    }

    @Test func iconsAreFoundInAPage() {
        #expect(FaviconStore.iconHref(in: #"<html><head><link rel="stylesheet" href="a.css"><LINK REL="shortcut icon" HREF="/i.png"></head>"#) == "/i.png")
        #expect(FaviconStore.iconHref(in: #"<link rel='apple-touch-icon' href='https://example.com/t.png'>"#) == "https://example.com/t.png")
        #expect(FaviconStore.iconHref(in: #"<link rel="stylesheet" href="a.css"><p>icon</p>"#) == nil)
    }

    /// One pattern over the whole page read to its end from every `<link`: a minute, with the window frozen.
    @Test(arguments: ["<link rel=x ", "<link ", "<link rel=\"icon ", "<link rel=icon href="]) func aPageWrittenToBeSlowIsnt(_ piece: String) {
        let page = String(repeating: piece, count: 200_000 / piece.count)
        let start = Date()
        #expect(FaviconStore.iconHref(in: page) == nil)
        #expect(Date().timeIntervalSince(start) < 5)
    }

    /// A link in a message can point at a file of any size.
    @Test func downloadsStopAtTheirLimit() async throws {
        try await withMock { mock in
            let url = try #require(URL(string: "http://127.0.0.1:\(mock.port)/_mock/log"))
            let all = try #require(try await URLSession.shared.data(from: url, upTo: 1_000_000))
            #expect(all.0.count > 10)
            #expect(all.0 == (try await URLSession.shared.data(from: url)).0)
            #expect(try await URLSession.shared.data(from: url, upTo: all.0.count) != nil)
            #expect(try await URLSession.shared.data(from: url, upTo: all.0.count - 1) == nil)
        }
    }

    /// Asked for the next page, this gateway sends the first again, under a total that says there are a billion.
    @Test(.timeLimit(.minutes(1))) func aGatewayThatRepeatsItsPagesIsntAskedForEver() async throws {
        try await withGateway(.standalone) { rig in
            _ = try await set(rig, ["endless_pages": 1])
            let (_, agent) = try await rig.signedIn()
            #expect(agent.connection == .connected)
            let asked = try await set(rig, [:])["pages_asked"] as? Int ?? .max
            #expect(asked < 100, "asked \(asked) times")
        }
    }

    /// This one takes the live connection and drops it straight away. (Nothing needed fixing here: it's kept so that stays so.)
    @Test(.timeLimit(.minutes(1))) func aGatewayThatHangsUpIsntAskedAgainAtOnce() async throws {
        try await withGateway(.standalone) { rig in
            let connection = GatewayConnection(baseURL: try #require(URL(string: rig.url)))
            try await connection.signIn(username: rig.username, password: rig.password)
            let before = try await set(rig, ["hang_up": 1])["sockets"] as? Int ?? 0
            let watching = Task { for await _ in await connection.changes() {} }
            try await Task.sleep(for: .seconds(4))
            watching.cancel()
            await connection.close()
            let made = (try await set(rig, [:])["sockets"] as? Int ?? .max) - before
            #expect(made >= 2, "it should try again: \(made)")
            #expect(made <= 6, "but not at once, for ever: \(made)")
        }
    }

    private func set(_ rig: Rig, _ values: [String: Any]) async throws -> [String: Any] {
        var request = URLRequest(url: try #require(URL(string: rig.url + "/_mock/set")))
        request.httpMethod = "POST"
        request.httpBody = try JSONSerialization.data(withJSONObject: values)
        let (data, _) = try await URLSession.shared.data(for: request)
        return try JSONSerialization.jsonObject(with: data) as? [String: Any] ?? [:]
    }
}

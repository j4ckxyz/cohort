import AppKit
import CohortUI
import HermesKit
import ScreenCaptureKit
import SwiftUI

// cohort-snapshot — renders the real Cohort views to PNGs without ever showing a window.
//
//   cohort-snapshot --out DIR [--mock URL] [--legacy URL] [--gateway URL] [--env .env] [--only name,name]
//
// Nothing ever appears on screen: the process uses the `.prohibited` activation policy (no Dock
// icon, never takes focus) and each window is ordered in *below the desktop wallpaper* with mouse
// events ignored. The window server still composites it, so ScreenCaptureKit captures exactly what
// the user would see — Liquid Glass, sidebar rows, SF Symbols — without it ever being visible.
// (Needs Screen Recording permission for the terminal; falls back to view caching without it.)

nonisolated(unsafe) var argv = Array(CommandLine.arguments.dropFirst())
func opt(_ name: String) -> String? {
    guard let i = argv.firstIndex(of: name), i + 1 < argv.count else { return nil }
    return argv[i + 1]
}

let outDir = URL(fileURLWithPath: opt("--out") ?? "snapshots")
let mockURL = opt("--mock")
let legacyURL = opt("--legacy")
let gatewayURL = opt("--gateway")   // Scripts/mock_hermes_gateway.py
let envPath = opt("--env")
let only = opt("--only").map { Set($0.split(separator: ",").map(String.init)) }
try? FileManager.default.createDirectory(at: outDir, withIntermediateDirectories: true)

func loadEnv(_ path: String) -> [String: String] {
    guard let text = try? String(contentsOfFile: path, encoding: .utf8) else { return [:] }
    var out: [String: String] = [:]
    for line in text.split(whereSeparator: \.isNewline) {
        guard !line.hasPrefix("#"), let eq = line.firstIndex(of: "=") else { continue }
        out[String(line[..<eq]).trimmingCharacters(in: .whitespaces)] =
            String(line[line.index(after: eq)...]).trimmingCharacters(in: .whitespaces).trimmingCharacters(in: CharacterSet(charactersIn: "\"'"))
    }
    return out
}

func freshModel() -> AppModel {
    let defaults = UserDefaults(suiteName: "cohort-snapshot-\(UUID().uuidString)")!
    return AppModel(store: AccountStore(directory: nil), secrets: InMemorySecretStore(), defaults: defaults)
}

func settle(_ model: AppModel? = nil, seconds: Double = 1.5) async {
    let end = Date().addingTimeInterval(seconds)
    while Date() < end {
        try? await Task.sleep(for: .milliseconds(50))
        if let model, model.agents.contains(where: { $0.connection == .connecting }) { continue }
    }
}

func render<V: View>(_ name: String, _ view: V, model: AppModel, size: CGSize, dark: Bool = false,
                     before: ((AppModel) async -> Void)? = nil) async {
    if let only, !only.contains(name) { return }
    let window = NSWindow(contentRect: NSRect(origin: .zero, size: size),
                          styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
                          backing: .buffered, defer: false)
    window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
    window.title = "Cohort"
    window.isReleasedWhenClosed = false
    let controller = NSHostingController(rootView: view.environment(model))
    controller.sizingOptions = []
    window.contentViewController = controller
    window.setContentSize(size)
    window.ignoresMouseEvents = true
    window.collectionBehavior = [.transient, .ignoresCycle, .canJoinAllSpaces]
    window.level = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.desktopWindow)) - 1)
    window.setFrameOrigin(NSPoint(x: 80, y: 80))
    window.orderFrontRegardless()
    await before?(model)
    await settle(model)
    let url = outDir.appending(path: "\(name).png")
    if let image = await captureWithScreenCaptureKit(window) {
        try? NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:])?.write(to: url)
    } else if let frameView = window.contentView?.superview,
              let rep = frameView.bitmapImageRepForCachingDisplay(in: frameView.bounds) {
        frameView.cacheDisplay(in: frameView.bounds, to: rep)
        try? rep.representation(using: .png, properties: [:])?.write(to: url)
        print("  (fallback capture: glass and sidebar rows may be missing)")
    }
    print("✓ \(url.path)")
    window.close()
}

func captureWithScreenCaptureKit(_ window: NSWindow) async -> CGImage? {
    guard CGPreflightScreenCaptureAccess() else { return nil }
    do {
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
        guard let scWindow = content.windows.first(where: { $0.windowID == CGWindowID(window.windowNumber) }) else { return nil }
        let config = SCStreamConfiguration()
        config.width = Int(scWindow.frame.width * window.backingScaleFactor)
        config.height = Int(scWindow.frame.height * window.backingScaleFactor)
        config.showsCursor = false
        config.ignoreShadowsSingleWindow = true
        return try await SCScreenshotManager.captureImage(contentFilter: SCContentFilter(desktopIndependentWindow: scWindow), configuration: config)
    } catch {
        print("  ScreenCaptureKit failed: \(error.localizedDescription)")
        return nil
    }
}

@MainActor
func run() async {
    let mainSize = CGSize(width: 1180, height: 740)

    await render("00-avatar-lab", AvatarLab(), model: freshModel(), size: CGSize(width: 1180, height: 900))
    await render("00-avatar-lab-dark", AvatarLab(), model: freshModel(), size: CGSize(width: 1180, height: 900), dark: true)

    // 1. First run / sign-in.
    await render("01-welcome", RootView(), model: freshModel(), size: CGSize(width: 720, height: 620))

    // 2. Help page with the copyable prompt.
    await render("02-help", HelpView(), model: freshModel(), size: CGSize(width: 600, height: 640))

    // 3. Main window against the mock server (three multiplexed profiles).
    if let mockURL {
        func mockModel() async -> AppModel {
            let m = freshModel()
            let base = try! HermesEndpoint.parse(mockURL)
            m.addAgentUnverified(endpoint: base, apiKey: "mock-default-key-0001", name: "Chief of Staff", pinned: true)
            m.addAgentUnverified(endpoint: HermesEndpoint(baseURL: base.baseURL, profile: "helix"), apiKey: "mock-helix-key-0002")
            m.addAgentUnverified(endpoint: HermesEndpoint(baseURL: base.baseURL, profile: "sidequest-content"), apiKey: "mock-sidequest-key-03")
            m.addAgentUnverified(endpoint: HermesEndpoint(baseURL: base.baseURL, profile: "research"), apiKey: "wrong")
            await m.connectAll()
            m.selection = .agent(m.agents[0].id)
            return m
        }
        let m = await mockModel()
        await render("03-main-light", RootView(), model: m, size: mainSize)
        await render("04-main-dark", RootView(), model: m, size: mainSize, dark: true)

        let m2 = await mockModel()
        m2.showAutomatedRuns = true
        await render("05-show-automated", RootView(), model: m2, size: mainSize)

        let m3 = await mockModel()
        await render("06-chat-streamed", RootView(), model: m3, size: mainSize) { model in
            model.startNewChat(in: model.agents[1])
            if let c = model.conversation(for: model.selection) {
                c.draftText = "What did you find on lipid nanoparticles?"
                c.send()
                while c.isBusy { try? await Task.sleep(for: .milliseconds(50)) }
            }
        }

        // Connect only the default agent: discovery should bring in the other profiles.
        let m5 = freshModel()
        m5.addAgentUnverified(endpoint: try! HermesEndpoint.parse(mockURL), apiKey: "mock-default-key-0001")
        await m5.connectAll()
        let locked = m5.agents.first { $0.account.endpoint.profile == "helix" }
        m5.selection = .agent((locked ?? m5.agents[0]).id)
        print("  discovered: " + m5.agents.map { "\($0.account.endpoint.profile ?? "default")\($0.needsKey ? " (needs key)" : "")" }.joined(separator: ", "))
        await render("11-discovered-profiles", RootView(), model: m5, size: mainSize)

        let m4 = await mockModel()
        m4.selection = .agent(m4.agents[3].id)
        await render("07-profile-key-error", RootView(), model: m4, size: mainSize)

        // Feedback round 2.
        func mockURLFor(_ path: String) -> URL { URL(string: mockURL + path)! }
        let a = await mockModel()
        let chief = a.agents[0]
        a.expandedAgents = [chief.id]
        a.appearance.showLinkIcons = true
        print("  chief conversations: " + chief.conversations.map { "\($0.source ?? "?")" }.joined(separator: ","))

        CohortDebug.expandToolDetails = true
        a.selection = .session(agent: chief.id, id: "20261126_181502_a1b2")
        await render("12-tool-details", RootView(), model: a, size: mainSize) { m in
            await m.conversation(for: m.selection)?.loadIfNeeded()
            try? await Task.sleep(for: .seconds(2))   // favicons
        }
        CohortDebug.expandToolDetails = false

        a.selection = .session(agent: chief.id, id: "20261126_074500_dd01")
        await render("13-cron-delivery-and-reply", RootView(), model: a, size: mainSize) { m in
            await m.conversation(for: m.selection)?.loadIfNeeded()
            try? await Task.sleep(for: .seconds(1.5))
        }

        // Realtime: a routine posts into the open chat and into another one.
        a.selection = .session(agent: chief.id, id: "20261126_074500_dd01")
        await render("14-realtime-and-unread", RootView(), model: a, size: mainSize) { m in
            await m.conversation(for: m.selection)?.loadIfNeeded()
            _ = try? await URLSession.shared.data(from: mockURLFor("/_mock/deliver?session=20261126_074500_dd01&job=Daily%20Surf%20catch-up%20(8am)&text=Update:%20swell%20picked%20up,%204-5%20ft%20at%206:30am."))
            _ = try? await URLSession.shared.data(from: mockURLFor("/_mock/deliver?session=20261126_093011_c3d4&job=Inbox%20cleanup&text=Your%20oat%20milk%20order%20shipped."))
            try? await Task.sleep(for: .milliseconds(1100))
            await m.pollAll()
            let c = m.conversation(for: m.selection)
            print("  realtime: open chat now has \(c?.items.count ?? 0) bubbles; last is routine “\(c?.items.last?.routine ?? "-")”")
            print("  unread grocery chat: \(chief.allSessions.first { $0.id == "20261126_093011_c3d4" }.map { m.isUnread(chief, $0) } ?? false)")
            try? await Task.sleep(for: .seconds(1))
        }

        a.selection = .routines(agent: chief.id, job: nil)
        await render("15-routines-grid", RootView(), model: a, size: mainSize)
        a.selection = .routines(agent: chief.id, job: "7f3e21")
        await render("16-routine-detail", RootView(), model: a, size: mainSize) { _ in try? await Task.sleep(for: .seconds(1.5)) }

        a.appearance.bubbleColor = .bot
        a.appearance.background = .aurora
        a.selection = .session(agent: chief.id, id: "20261126_074500_dd01")
        await render("17-themed-chat-dark", RootView(), model: a, size: mainSize, dark: true) { m in
            m.conversation(for: m.selection)?.draftText = "Perfect, set an alarm for 6"
            try? await Task.sleep(for: .seconds(1))
        }
        await render("18-settings-appearance", SettingsView(tab: .appearance), model: a, size: CGSize(width: 720, height: 640))
        a.appearance.bubbleColor = .accent
        a.appearance.background = .none
        await render("19-settings-servers-key", SettingsView(tab: .servers), model: a, size: CGSize(width: 720, height: 560))
        await render("19b-settings-general", SettingsView(tab: .general), model: a, size: CGSize(width: 720, height: 560))
        await render("19c-settings-privacy", SettingsView(tab: .privacy), model: a, size: CGSize(width: 720, height: 420))
        await render("20-new-bot-sheet", NewBotSheet(name: "Research Assistant"), model: a, size: CGSize(width: 500, height: 420))

        // Create a bot against the mock: the sheet's job ends once the agent has been asked; the
        // bot shows as "Setting up…" in the sidebar, then appears for real.
        let b = freshModel()
        b.addAgentUnverified(endpoint: try! HermesEndpoint.parse(mockURL), apiKey: "mock-default-key-0001")
        await b.connectAll()
        b.selection = .agent(b.agents[0].id)
        let t0 = Date()
        do {
            try await b.startCreatingBot(displayName: "Research Assistant", purpose: "Reads new papers", on: b.agents[0])
            print("  bot creation started in \(String(format: "%.1f", Date().timeIntervalSince(t0)))s; pending: \(b.pendingBots.map(\.profile))")
        } catch {
            print("  create bot FAILED: \(error)")
        }
        await render("21a-bot-setting-up", RootView(), model: b, size: mainSize) { _ in try? await Task.sleep(for: .seconds(1.5)) }
        for _ in 0..<60 where !b.pendingBots.isEmpty { try? await Task.sleep(for: .seconds(0.5)) }
        print("  after wait: pending=\(b.pendingBots.map(\.profile)) agents=\(b.agents.map { $0.account.endpoint.profile ?? "default" }) in \(Int(Date().timeIntervalSince(t0)))s")
        await render("21-bot-created", RootView(), model: b, size: mainSize)

        // Background turns: a slow reply keeps going while you read another chat, and a fresh
        // launch (same saved state) picks the run up again.
        if only == nil || only!.contains(where: { $0.hasPrefix("30") }) {
            let dir = FileManager.default.temporaryDirectory.appending(path: "cohort-snap-\(UUID().uuidString)")
            let suite = "cohort-snapshot-bg-\(UUID().uuidString)"
            let secrets = InMemorySecretStore()
            func bgModel() -> AppModel {
                AppModel(store: AccountStore(directory: dir), secrets: secrets, defaults: UserDefaults(suiteName: suite)!)
            }
            let bg = bgModel()
            bg.addAgentUnverified(endpoint: try! HermesEndpoint.parse(mockURL), apiKey: "mock-default-key-0001")
            bg.addAgentUnverified(endpoint: HermesEndpoint(baseURL: try! HermesEndpoint.parse(mockURL).baseURL, profile: "helix"), apiKey: "mock-helix-key-0002")
            await bg.connectAll()
            print("  runs supported: \(bg.agents[0].server?.supportsRuns == true)")
            bg.startNewChat(in: bg.agents[0])
            let chat = bg.conversation(for: bg.selection)!
            chat.draftText = "Take it slow and plan my week"
            chat.send()
            try? await Task.sleep(for: .seconds(1.5))
            let other = bg.agents[1]
            bg.expandedAgents = [bg.agents[0].id]
            bg.selection = other.conversations.first.map { .session(agent: other.id, id: $0.id) } ?? .agent(other.id)
            print("  working: \(bg.isWorking(bg.agents[0])) session=\(chat.sessionID ?? "nil")")
            await render("30a-working-elsewhere", RootView(), model: bg, size: mainSize)
            await render("30a-working-elsewhere-dark", RootView(), model: bg, size: mainSize, dark: true)
            // "Relaunch": a new model from the same saved state, while the run is still going.
            let relaunched = bgModel()
            relaunched.start()
            for _ in 0..<40 where relaunched.agents.first?.connection != .connected { try? await Task.sleep(for: .seconds(0.25)) }
            try? await Task.sleep(for: .seconds(0.5))
            if let sid = chat.sessionID { relaunched.selection = .session(agent: relaunched.agents[0].id, id: sid) }
            let resumed = relaunched.conversation(for: relaunched.selection)
            print("  relaunched: busy=\(resumed?.isBusy == true) working=\(relaunched.isWorking(relaunched.agents[0]))")
            await render("30b-resumed-after-relaunch", RootView(), model: relaunched, size: mainSize) { _ in try? await Task.sleep(for: .seconds(0.5)) }
            for _ in 0..<60 where resumed?.isBusy == true { try? await Task.sleep(for: .seconds(0.25)) }
            print("  resumed reply: " + (resumed?.items.last.map { "\($0.role) “\($0.text.prefix(50))”" } ?? "none"))
            print("  original finished too: busy=\(chat.isBusy) last=“\(chat.items.last?.text.prefix(40) ?? "")”")
            await render("30c-resumed-finished", RootView(), model: relaunched, size: mainSize)
        }

        // Another client (Discord, a phone) starts a reply: Cohort notices on its next poll.
        if only == nil || only!.contains("32-remote-work") {
            let rw = await mockModel()
            let chief = rw.agents[0]
            if let s = chief.conversations.first(where: { $0.source == "discord" }) ?? chief.conversations.first {
                let outsider = HermesClient(endpoint: chief.account.endpoint, apiKey: "mock-default-key-0001")
                _ = try? await outsider.submitRun(sessionID: s.id, message: "Take it slow: what's on this weekend?", idempotencyKey: UUID().uuidString)
                try? await Task.sleep(for: .seconds(1))
                await rw.pollAll()
                print("  remote work seen: agent=\(rw.isWorking(chief)) session=\(rw.isWorking(chief, session: s.id))")
                rw.expandedAgents = [chief.id]
                rw.selection = .session(agent: chief.id, id: s.id)
                await render("32-remote-work", RootView(), model: rw, size: mainSize) { m in
                    await m.conversation(for: m.selection)?.loadIfNeeded()
                }
                for _ in 0..<40 where rw.isWorking(chief) { await rw.pollAll(); try? await Task.sleep(for: .seconds(0.5)) }
                print("  after reply: agent working=\(rw.isWorking(chief))")
            }
        }

        // Hide Personal Info.
        let pv = await mockModel()
        pv.appearance.hidePersonalInfo = true
        pv.selection = .session(agent: pv.agents[0].id, id: "20261126_190000_md01")
        pv.expandedAgents = [pv.agents[0].id]
        await render("31-hide-personal-info", RootView(), model: pv, size: CGSize(width: 1180, height: 1400)) { m in
            await m.conversation(for: m.selection)?.loadIfNeeded()
            try? await Task.sleep(for: .seconds(2))
        }

        // Media: attachments, agent MEDIA tags, YouTube, web images and video, timeline notices.
        let md = await mockModel()
        md.selection = .session(agent: md.agents[0].id, id: "20261126_190000_md01")
        await render("23-media-off", RootView(), model: md, size: CGSize(width: 1180, height: 1300)) { m in
            await m.conversation(for: m.selection)?.loadIfNeeded()
        }
        md.appearance.loadWebMedia = true
        md.appearance.showLinkIcons = true
        await render("24-media-chat", RootView(), model: md, size: CGSize(width: 1180, height: 2300)) { m in
            await m.conversation(for: m.selection)?.loadIfNeeded()
            try? await Task.sleep(for: .seconds(1))
            if let c = m.conversation(for: m.selection) {
                print("  media chat: " + c.items.map { i in
                    "\(i.role == .user ? "U" : i.role == .event ? "E" : "A")[\(i.media.map(\.id).map { String($0.prefix(14)) }.joined(separator: ","))]"
                }.joined(separator: " "))
            }
            try? await Task.sleep(for: .seconds(5))
        }

        // Attachments: files from the picker / Finder, a pasted screenshot, and ones Hermes can't take.
        let fixtures = attachmentFixtures()
        let at = await mockModel()
        at.startNewChat(in: at.agents[0])
        await render("40-attachments-composer", RootView(), model: at, size: mainSize) { m in
            guard let c = m.conversation(for: m.selection) else { return }
            c.attach([fixtures.photo, fixtures.notes, fixtures.pdf, fixtures.code])
            let pb = NSPasteboard(name: .init("cohort-snapshot-\(UUID().uuidString)"))
            pb.clearContents()
            pb.setData(try? Data(contentsOf: fixtures.photo), forType: .png)
            print("  paste picture → attached: \(c.attach(from: pb))")
            pb.clearContents()
            pb.setString("just text", forType: .string)
            print("  paste text → attached: \(c.attach(from: pb)) (expect false)")
            pb.clearContents()
            pb.setString("Copied from a document", forType: .string)
            pb.setData(NSImage(systemSymbolName: "photo", accessibilityDescription: nil)?.tiffRepresentation, forType: .tiff)
            print("  paste rich text with picture → attached: \(c.attach(from: pb)) (expect false)")
            while c.attachmentsLoading > 0 { try? await Task.sleep(for: .milliseconds(50)) }
            c.attach([fixtures.song])
            while c.attachmentsLoading > 0 { try? await Task.sleep(for: .milliseconds(50)) }
            print("  refused mp3: \(c.attachmentError ?? "NOT REFUSED")")
            c.attach([fixtures.binary])
            while c.attachmentsLoading > 0 { try? await Task.sleep(for: .milliseconds(50)) }
            print("  refused binary: \(c.attachmentError ?? "NOT REFUSED")")
            print("  attachments: " + c.draftAttachments.map { "\($0.name) [\($0.detail)]" }.joined(separator: ", "))
            c.draftText = "Can you check these over?"
        }
        await render("41-attachments-sent", RootView(), model: at, size: mainSize) { m in
            guard let c = m.conversation(for: m.selection) else { return }
            c.attachmentError = nil
            c.send()
            while c.isBusy { try? await Task.sleep(for: .milliseconds(50)) }
            if case .failed(let e) = c.phase { print("  send FAILED: \(e.fullMessage)") }
            print("  reply: \(c.items.last?.text.prefix(80) ?? "-")")
            await c.reload()   // the server's copy of the turn, not the optimistic bubble
            let user = c.items.first { $0.role == .user }
            print("  reloaded user turn: text=“\(user?.text ?? "-")” media=\(user?.media.map { String($0.id.prefix(18)) } ?? [])")
            print("  sidebar title: \(c.title)")
            try? await Task.sleep(for: .seconds(1))
        }
        // Text files only (no pictures) still go as a background run.
        let tr = await mockModel()
        tr.startNewChat(in: tr.agents[0])
        await render("42-document-run", RootView(), model: tr, size: mainSize) { m in
            guard let c = m.conversation(for: m.selection) else { return }
            c.attach([fixtures.notes])
            while c.attachmentsLoading > 0 { try? await Task.sleep(for: .milliseconds(50)) }
            c.send()
            while c.isBusy { try? await Task.sleep(for: .milliseconds(50)) }
            print("  document run reply: \(c.items.last?.text.prefix(60) ?? "-")")
        }

        // A live reply that attaches a picture: it must still show after the transcript reloads.
        let lv = await mockModel()
        lv.appearance.backgroundReplies = false   // live pictures come with the session stream
        await render("25-live-picture", RootView(), model: lv, size: mainSize) { m in
            m.startNewChat(in: m.agents[0])
            guard let c = m.conversation(for: m.selection) else { return }
            c.draftText = "Can you send me a picture of the sunset?"
            c.send()
            while c.isBusy { try? await Task.sleep(for: .milliseconds(50)) }
            await c.reload()
            let path = "/home/ubuntu/.hermes/images/sunset.png"
            let saved = m.media.capturedFile(path: path, host: m.agents[0].account.endpoint.displayHost)
            print("  live picture: user bubbles=\(c.items.filter { $0.role == .user }.count) media=\(c.items.last?.media.map(\.id) ?? []) captured=\(saved?.lastPathComponent ?? "NO")")
            try? await Task.sleep(for: .seconds(1))
        }

        CohortDebug.autoplayMedia = true
        md.selection = .session(agent: md.agents[0].id, id: "20261126_190000_md01")
        await render("26-media-playing", RootView(), model: md, size: CGSize(width: 1180, height: 1100)) { _ in
            try? await Task.sleep(for: .seconds(9))
        }
        CohortDebug.scrollToTop = true
        let top = await mockModel()
        top.appearance.loadWebMedia = true
        top.selection = .session(agent: top.agents[0].id, id: "20261126_190000_md01")
        await render("26b-media-top-playing", RootView(), model: top, size: CGSize(width: 1180, height: 1100)) { m in
            await m.conversation(for: m.selection)?.loadIfNeeded()
            try? await Task.sleep(for: .seconds(10))
        }
        CohortDebug.scrollToTop = false
        CohortDebug.autoplayMedia = false
    }

    // Prompts, read-only chats, undelivered messages and Markdown.
    if let mockURL, only == nil || only!.contains(where: { $0.hasPrefix("5") }) {
        func set(_ settings: [String: Any]) async {
            var r = URLRequest(url: URL(string: mockURL + "/_mock/set")!)
            r.httpMethod = "POST"
            r.httpBody = try? JSONSerialization.data(withJSONObject: settings)
            _ = try? await URLSession.shared.data(for: r)
        }
        func chat(_ session: String) async -> (AppModel, ConversationState) {
            let m = freshModel()
            let agent = m.addAgentUnverified(endpoint: try! HermesEndpoint.parse(mockURL), apiKey: "mock-default-key-0001", name: "Chief of Staff")
            await m.connect(agent)
            m.expandedAgents = [agent.id]
            m.selection = .session(agent: agent.id, id: session)
            let c = m.conversation(for: m.selection)!
            await c.loadIfNeeded()
            return (m, c)
        }
        let own = "20261126_181502_a1b2"
        for (name, key) in [("50-approval", "approval"), ("51-question", "clarify")] {
            await set([key: true, "enforce_origin": true])
            let (m, c) = await chat(own)
            c.draftText = "Clean up the build folder"
            c.send()
            for _ in 0..<200 where c.prompts.isEmpty { try? await Task.sleep(for: .milliseconds(50)) }
            c.draftText = "Keep the logs, though"
            await render(name, RootView(), model: m, size: mainSize, dark: key == "clarify")
            c.stop()
            for _ in 0..<100 where c.isBusy { try? await Task.sleep(for: .milliseconds(50)) }
            await set([key: false, "enforce_origin": false])
        }
        await set(["enforce_origin": true])
        let (ro, _) = await chat("20261126_074500_dd01")
        await render("52-read-only", RootView(), model: ro, size: mainSize)
        await set(["enforce_origin": false, "reject_runs": 1])
        let (nd, failed) = await chat("20261126_093011_c3d4")
        failed.draftText = "Add two pints of milk, please"
        failed.send()
        for _ in 0..<200 where failed.isBusy { try? await Task.sleep(for: .milliseconds(50)) }
        await render("53-not-delivered", RootView(), model: nd, size: mainSize)
        let (md, formatted) = await chat("20261126_074500_dd01")
        formatted.items = [ChatItem(id: "q", role: .user, text: "Compare them, and show me the script"), ChatItem(id: "a", role: .assistant, text: """
        Here's how they **compare**:

        | Break | Height | Wind | Notes |
        |:------|-------:|:----:|:------|
        | Pier | 3–4 ft | offshore | Best at **7am** |
        | North jetty | 2 ft | cross | `flat` by noon |

        And the script:

        ```python
        # Fetch today's forecast
        import json, urllib.request

        def forecast(spot: str, days=3):
            url = f"https://api.example.com/{spot}?days={days}"
            with urllib.request.urlopen(url) as r:
                return json.load(r) or None
        ```

        - Run it with `python3 surf.py`
        """)]
        await render("54-markdown", RootView(), model: md, size: mainSize) { _ in }
        await render("54-markdown-dark", RootView(), model: md, size: mainSize, dark: true) { _ in }
        let (rt, _) = await chat(own)
        await render("55-routine-editor", RoutineEditorPreview(agent: rt.agents[0]), model: rt, size: CGSize(width: 480, height: 620))
        rt.selection = .routines(agent: rt.agents[0].id, job: rt.agents[0].jobs.first?.id)
        await render("56-routine-detail", RootView(), model: rt, size: mainSize)
        rt.showInspector = true
        await render("57-inspector", RootView(), model: rt, size: CGSize(width: 1180, height: 1300)) { m in
            m.selection = .session(agent: m.agents[0].id, id: own)
            try? await Task.sleep(for: .seconds(1))
        }
    }

    if let legacyURL {
        let m = freshModel()
        m.addAgentUnverified(endpoint: try! HermesEndpoint.parse(legacyURL), apiKey: "mock-default-key-0001", name: "Old Hermes")
        await m.connectAll()
        m.selection = .agent(m.agents[0].id)
        await render("08-legacy-server", RootView(), model: m, size: mainSize)
    }

    if let gatewayURL {
        await render("60-add-agent", ConnectPreview(), model: freshModel(), size: CGSize(width: 480, height: 400))
        await render("61-add-agent-key", ConnectPreview(method: .key), model: freshModel(), size: CGSize(width: 480, height: 400))
        await render("62-sign-in-error", ConnectPreview(method: .password, error: .signInRejected), model: freshModel(), size: CGSize(width: 480, height: 460))
        let g = freshModel()
        do { try await g.signIn(address: gatewayURL, username: "admin", password: "mock-password") } catch { print("  gateway: \(error)") }
        await render("63-gateway", RootView(), model: g, size: mainSize)
        await render("64-gateway-inspector", RootView(), model: g, size: CGSize(width: 1180, height: 1100))
        await render("65-gateway-new-bot", NewBotSheet(name: "Research Assistant"), model: g, size: CGSize(width: 500, height: 420))
        await render("67-settings-servers", SettingsView(tab: .servers), model: g, size: CGSize(width: 720, height: 560))
        await render("67b-settings-servers-dark", SettingsView(tab: .servers), model: g, size: CGSize(width: 720, height: 560), dark: true)
        g.appearance.hidePersonalInfo = true
        await render("67c-settings-servers-private", SettingsView(tab: .servers), model: g, size: CGSize(width: 720, height: 560))
        g.appearance.hidePersonalInfo = false
        if let mockURL, let base = try? HermesEndpoint.parse(mockURL) {
            g.addAgentUnverified(endpoint: base, apiKey: "mock-default-key-0001")
            await g.connectAll()
            await render("68-two-servers", RootView(), model: g, size: mainSize)
            await render("68b-settings-two-servers", SettingsView(tab: .servers), model: g, size: CGSize(width: 720, height: 1000))
            if let key = g.servers.first(where: { $0.signIn == nil }) { g.logOut(of: key) }
        }
        for a in g.agents { a.connection = .failed(.signInExpired) }
        await render("69-settings-signed-out", SettingsView(tab: .servers), model: g, size: CGSize(width: 720, height: 560))
        await render("66-signed-out", RootView(), model: g, size: mainSize)
    }

    // 4. The real server from .env.
    if let envPath {
        let env = loadEnv(envPath)
        if let url = env["HERMES_API_ENDPOINT"], let key = env["HERMES_API_KEY"], let ep = try? HermesEndpoint.parse(url, profile: env["HERMES_PROFILE"]) {
            let m = freshModel()
            m.addAgentUnverified(endpoint: ep, apiKey: key)
            for (k, v) in env where k.hasPrefix("HERMES_KEY_") {
                let profile = k.dropFirst("HERMES_KEY_".count).lowercased().replacingOccurrences(of: "_", with: "-")
                m.addAgentUnverified(endpoint: HermesEndpoint(baseURL: ep.baseURL, profile: profile), apiKey: v)
            }
            await m.connectAll()
            print("  real server agents: " + m.agents.map { "\($0.account.endpoint.profile ?? "default")\($0.needsKey ? " (needs key)" : $0.connection == .connected ? " (connected)" : "")" }.joined(separator: ", "))
            m.selection = .agent(m.agents[0].id)
            // Big transcripts (500+ messages) take a moment over the network.
            if let c = m.conversation(for: m.selection) {
                await c.loadIfNeeded()
                print("  opened “\(c.title)”: \(c.items.count) bubbles, phase \(c.phase)")
            }
            for agent in m.agents {
                let bySource = Dictionary(grouping: agent.conversations, by: { $0.source ?? "?" }).mapValues(\.count)
                print("  \(agent.displayName): \(agent.conversations.count) chats \(bySource.sorted { $0.key < $1.key })")
            }
            if let agent = m.agents.first, let found = try? await agent.client.scanSources() {
                print("  source scan: \(found.sorted())")
            }
            m.expandedAgents = [m.agents[0].id]
            await render("09-real-server", RootView(), model: m, size: mainSize)
            // Chats started from an API client: Hermes stamps those user turns internal_notification.
            if let first = m.agents.first,
               let s = first.conversations.first(where: { $0.source == "api_server" && ($0.title ?? "").contains("Tail") })
                ?? first.conversations.first(where: { $0.source == "api_server" && ($0.message_count ?? 0) > 2 }) {
                m.selection = .session(agent: first.id, id: s.id)
                await render("27-real-api-chat", RootView(), model: m, size: mainSize) { m in
                    await m.conversation(for: m.selection)?.loadIfNeeded()
                    let items = m.conversation(for: m.selection)?.items ?? []
                    print("  real api chat “\(s.title ?? s.id)”: \(items.filter { $0.role == .user }.count) of your messages, \(items.filter { $0.role == .assistant }.count) replies, \(items.filter { $0.role == .event }.count) notices")
                }
                m.appearance.hidePersonalInfo = true
                m.expandedAgents = [first.id]
                await render("27b-real-api-chat-private", RootView(), model: m, size: mainSize, dark: true)
                m.appearance.hidePersonalInfo = false
            }
            if let first = m.agents.first,
               let wanted = ProcessInfo.processInfo.environment["COHORT_SHOT_SESSION"],
               let s = first.conversations.first(where: { $0.id == wanted }) {
                m.selection = .session(agent: first.id, id: s.id)
                await render("28-real-media-chat", RootView(), model: m, size: CGSize(width: 1180, height: 1100)) { m in
                    await m.conversation(for: m.selection)?.loadIfNeeded()
                    try? await Task.sleep(for: .seconds(2))
                    let items = m.conversation(for: m.selection)?.items ?? []
                    print("  real media chat “\(s.title ?? s.id)”: \(items.flatMap(\.media).count) media items")
                    try? await Task.sleep(for: .seconds(3))
                }
            }
            if let first = m.agents.first {
                m.selection = .routines(agent: first.id, job: nil)
                await render("22-real-routines", RootView(), model: m, size: mainSize)
                if let job = first.sortedJobs.first(where: { $0.displayName.hasPrefix("Important email") })
                    ?? first.sortedJobs.first(where: { ($0.runCount ?? 0) > 0 && !$0.isPaused }) {
                    m.selection = .routines(agent: first.id, job: job.id)
                    await render("23-real-routine-detail", RootView(), model: m, size: mainSize) { _ in try? await Task.sleep(for: .seconds(4)) }
                }
                m.selection = .agent(first.id)
            }
            await render("10-real-server-dark", RootView(), model: m, size: mainSize, dark: true)
        }
    }
}

let app = NSApplication.shared
app.setActivationPolicy(.prohibited)
Task { @MainActor in
    await run()
    exit(0)
}
app.run()

/// Sample files for the attachment scenes, written to a temporary folder.
func attachmentFixtures() -> (photo: URL, notes: URL, pdf: URL, code: URL, song: URL, binary: URL) {
    let dir = FileManager.default.temporaryDirectory.appending(path: "cohort-fixtures-\(UUID().uuidString)")
    try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    // A 3000×2000 photo: large enough that it has to be scaled down.
    let photo = dir.appending(path: "Cabin deck.png")
    let size = NSSize(width: 3000, height: 2000)
    let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 3000, pixelsHigh: 2000, bitsPerSample: 8, samplesPerPixel: 4,
                               hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
    NSGradient(colors: [.systemOrange, .systemPink, .systemIndigo])!.draw(in: NSRect(origin: .zero, size: size), angle: -60)
    NSGraphicsContext.restoreGraphicsState()
    try? rep.representation(using: .png, properties: [:])?.write(to: photo)

    let notes = dir.appending(path: "trip-notes.md")
    try? "# Weekend\n- Leave Friday 6pm\n- Dog food, firewood\n- Check https://example.com/map.png".write(to: notes, atomically: true, encoding: .utf8)
    let code = dir.appending(path: "deploy.sh")
    try? "#!/bin/sh\nrsync -avz --delete build/ server:/srv/www/\n".write(to: code, atomically: true, encoding: .utf8)

    let pdf = dir.appending(path: "Booking confirmation.pdf")
    var box = CGRect(x: 0, y: 0, width: 612, height: 792)
    if let ctx = CGContext(pdf as CFURL, mediaBox: &box, nil) {
        for page in 1...2 {
            ctx.beginPDFPage(nil)
            let line = CTLineCreateWithAttributedString(NSAttributedString(string: "Pine Hollow Cabin, booking page \(page)",
                                                                          attributes: [.font: NSFont.systemFont(ofSize: 18)]))
            ctx.textPosition = CGPoint(x: 72, y: 700)
            CTLineDraw(line, ctx)
            ctx.endPDFPage()
        }
        ctx.closePDF()
    }
    let song = dir.appending(path: "voice memo.mp3")
    try? Data([0x49, 0x44, 0x33, 0x04, 0, 0, 0, 0]).write(to: song)
    let binary = dir.appending(path: "firmware.bin")
    try? Data([0x7F, 0x45, 0x4C, 0x46, 0, 1, 2, 0, 0, 0]).write(to: binary)
    return (photo, notes, pdf, code, song, binary)
}


import AppKit
import Foundation
import HermesKit
import Observation
import SwiftUI
import Testing
@testable import CohortUI

/// The main window, chats in windows of their own, and the sidebar.
@Suite struct WindowTests {
    @Test func chatInItsOwnWindowCountsAsRead() async throws {
        try await withMock { mock in
            let (model, agent) = try await mock.app()
            let unread = { (id: String) in agent.allSessions.first { $0.id == id }.map { model.isUnread(agent, $0) } }
            let c = try #require(model.conversation(for: .session(agent: agent.id, id: Mock.other)))
            await c.opened()
            #expect(!model.isDisplayed(c))
            model.windowOpened(c)
            #expect(model.isDisplayed(c))
            try await Task.sleep(for: .seconds(2))   // unread is judged to the second
            try await mock.say("seen in the other window", in: Mock.other)
            await model.poll(agent)
            #expect(unread(Mock.other) == false)

            model.windowClosed(c)
            try await Task.sleep(for: .seconds(2))   // unread is judged to the second
            try await mock.say("nobody sees this", in: Mock.other)
            await model.poll(agent)
            #expect(unread(Mock.other) == true)
        }
    }

    @Test func windowsHearThatTheirChatIsGone() async throws {
        try await withMock { mock in
            let (model, agent) = try await mock.app()
            nonisolated(unsafe) var told = false
            let gone = withObservationTracking { model.wasRemoved(agent, sessionID: Mock.other) } onChange: { told = true }
            #expect(!gone)
            let session = try #require(agent.allSessions.first { $0.id == Mock.other })
            await model.archiveSession(agent, session)
            #expect(told)
            #expect(model.wasRemoved(agent, sessionID: Mock.other))
        }
    }

    @Test func closedMainWindowShowsNothing() async throws {
        try await withMock { mock in
            let (model, agent) = try await mock.app()
            let c = try #require(model.conversation(for: model.selection))
            await c.opened()
            model.mainWindowOpen = false
            try await Task.sleep(for: .seconds(2))   // unread is judged to the second
            try await mock.say("the window is closed", in: Mock.chat)
            await model.poll(agent)
            let unread = { agent.allSessions.first { $0.id == Mock.chat }.map { model.isUnread(agent, $0) } }
            #expect(unread() == true)
            model.mainWindowOpen = true
            model.becameActive()
            #expect(unread() == false)
        }
    }

    @Test func openChatIsRememberedAcrossLaunches() async throws {
        try await withMock { mock in
            let (first, agent) = try await mock.app(showing: nil)
            first.selection = .session(agent: agent.id, id: Mock.discord)
            #expect(first.lastSelection == .session(agent: agent.id, id: Mock.discord))
            // Gone from the server meanwhile: the bot's own row.
            agent.allSessions.removeAll { $0.id == Mock.discord }
            #expect(first.lastSelection == .agent(agent.id))
            first.agents.removeAll()
            #expect(first.lastSelection == nil)
        }
    }

    @Test func nextChatGoesThroughOpenBotsAndRound() async throws {
        try await withMock { mock in
            let (model, agent) = try await mock.app(showing: nil)
            model.expandedAgents = [agent.id]
            let ids = model.sidebarChats(agent).prefix(30).map(\.id)
            try #require(ids.count > 1)
            model.selection = .agent(agent.id)
            var seen: [String] = []
            for _ in ids {
                model.selectNextChat(1)
                if case .session(_, let id)? = model.selection { seen.append(id) }
            }
            #expect(seen == Array(ids))
            model.selectNextChat(1)
            #expect(model.selection == .session(agent: agent.id, id: ids[0]))
            model.selectNextChat(-1)
            #expect(model.selection == .session(agent: agent.id, id: ids[ids.count - 1]))
        }
    }

    @Test func searchListsTheChatsItFinds() async throws {
        try await withMock { mock in
            let (model, agent) = try await mock.app()
            let all = model.sidebarChats(agent)
            let wanted = try #require(all.first { !($0.title ?? "").isEmpty })
            model.searchText = wanted.title!.uppercased()
            let found = model.sidebarChats(agent)
            #expect(found.contains { $0.id == wanted.id })
            #expect(found.count < all.count)
            #expect(model.otherAgents.contains { $0 === agent })
            model.searchText = "no chat says this"
            #expect(model.sidebarChats(agent).isEmpty)
        }
    }

    @Test func translucentUnlessYouChoseAnother() throws {
        let name = "cohort-tests-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let look = AppearanceSettings(defaults: defaults, directory: nil)
        #expect(look.background == .translucent)
        #expect(!look.hasWallpaper)
        #expect(look.textSize == AppearanceSettings.normalTextSize)
        look.background = .none
        look.textSize = 18
        let again = AppearanceSettings(defaults: defaults, directory: nil)
        #expect(again.background == .none)
        #expect(again.textSize == 18)
        defaults.set(500.0, forKey: "textSize")
        #expect(AppearanceSettings(defaults: defaults, directory: nil).textSize == AppearanceSettings.textSizes.upperBound)
    }

    /// macOS draws the toolbar's backdrop over a scroll view's whole top inset, and SwiftUI used to push a
    /// short chat down with a huge one: a grey band that came and went with the mouse.
    @Test(arguments: [true, false]) func shortChatHasNoTallTopInset(empty: Bool) async throws {
        try await withMock { mock in
            let (model, agent) = try await mock.app()
            if empty { model.startNewChat(in: agent) }
            let c = try #require(model.conversation(for: model.selection))
            await c.opened()
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 700, height: 2400), styleMask: [.titled], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = NSHostingView(rootView: ConversationView(conversation: c).environment(model).frame(width: 700, height: 2400))
            func find(_ v: NSView) -> NSScrollView? {
                if let s = v as? NSScrollView, s.frame.height > 1000 { return s }
                return v.subviews.lazy.compactMap(find).first
            }
            try await eventually("the messages should fill the space they have") {
                window.contentView?.layoutSubtreeIfNeeded()
                let scroll = window.contentView.flatMap(find)
                return (scroll?.documentView?.frame.height ?? 0) > 2000 && (scroll?.contentInsets.top ?? .infinity) < 100
            }
            window.contentView = nil
            window.close()
        }
    }
}

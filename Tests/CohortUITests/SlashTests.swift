import AppKit
import Carbon.HIToolbox
import Foundation
import HermesKit
import Testing
@testable import CohortUI

@Suite struct SlashLineTests {
    @Test func tellsCommandsFromMessages() {
        #expect(SlashLine("/status")?.name == "status")
        #expect(SlashLine("  /Plan the trip\nby train ")?.text == "/plan the trip\nby train")
        for message in ["hello", "/", "/usr/local/bin is full", "/ words", "see /status", "//", ""] { #expect(SlashLine(message) == nil, "\(message)") }
        #expect(SlashLine("/compare a/b")?.argument == "a/b")
    }

    private let commands = [
        SlashCommand(name: "new", detail: "Start a new chat", hint: "[message]", kind: .app, aliases: ["reset"]),
        SlashCommand(name: "model", detail: "Choose the model", hint: "<model>", options: ["big-1", "small-2"], kind: .app),
        SlashCommand(name: "status", detail: "Show the session"),
        SlashCommand(name: "reasoning", detail: "Set the effort", hint: "[low|high]", options: ["low", "high"]),
        SlashCommand(name: "draft", detail: "Start a letter", hint: "<name>"),
        SlashCommand(name: "rarely", detail: "A skill for rainy days", kind: .skill, usage: 1),
        SlashCommand(name: "often", detail: "A skill", kind: .skill, usage: 9),
        SlashCommand(name: "bundled", detail: "Came with Hermes", kind: .skill, bundled: true),
    ]
    private func found(_ text: String) -> [String] { SlashSuggestion.matching(text, in: commands).map(\.title) }

    @Test func listsWhatMatches() {
        #expect(found("/") == ["/new", "/model", "/status", "/reasoning", "/draft", "/often", "/rarely"])
        #expect(found("/r") == ["/new", "/reasoning", "/rarely", "/draft"])
        #expect(found("/reset") == ["/new"])
        #expect(found("/bund") == ["/bundled"])
        #expect(found("/rain") == ["/rarely"])
        #expect(found("/STAT") == ["/status"])
        for none in ["/zzz", "hello", "/usr/bin", "/ ", "/status\n", "/status x"] { #expect(found(none).isEmpty, "\(none)") }
    }

    @Test func listsWhatCanFollow() {
        #expect(found("/reasoning ") == ["low", "high"])
        #expect(found("/reasoning h") == ["high"])
        #expect(found("/reasoning high").isEmpty)
        #expect(found("/model 2") == ["small-2"])
        let pick = SlashSuggestion.matching("/reasoning ", in: commands)[1]
        #expect(pick.line == "/reasoning high" && !pick.isOpenEnded)
    }

    @Test func knowsWhatIsReadyToRun() {
        func first(_ text: String) -> SlashSuggestion { SlashSuggestion.matching(text, in: commands)[0] }
        #expect(!first("/stat").isOpenEnded)
        #expect(first("/dra").isOpenEnded && first("/draft").isOpenEnded)
        #expect(first("/oft").isOpenEnded && !first("/often").isOpenEnded)
    }

    @Test func menuFollowsTheKeys() {
        let menu = SlashMenu()
        menu.update("/", commands)
        #expect(menu.current?.title == "/new")
        menu.move(-1)
        #expect(menu.current?.title == "/rarely")
        menu.move(1)
        menu.move(1)
        #expect(menu.current?.title == "/model")
        // The same text again (the list was reloaded) keeps the place; more typing goes to the best match.
        menu.update("/", commands)
        #expect(menu.current?.title == "/model")
        menu.update("/s", commands)
        #expect(menu.current?.title == "/status")
        menu.close()
        menu.update("/s", commands)
        #expect(!menu.isOpen)
        menu.update("/st", commands)
        #expect(menu.isOpen)
        // What you type after a command is yours until you choose otherwise.
        menu.update("/reasoning ", commands)
        #expect(menu.isOpen && menu.current == nil)
        menu.move(1)
        #expect(menu.current?.title == "low")
    }
}

@Suite(.serialized) struct SlashCommandTests {
    private func run(_ text: String, in c: ConversationState) async throws -> ChatItem {
        let before = Set(c.items.map(\.id))
        c.draftText = text
        c.send()
        try await eventually("\(text) should answer", within: 60) { c.items.contains { !before.contains($0.id) && $0.command?.running == false } }
        return try #require(c.items.last { !before.contains($0.id) && $0.command != nil })
    }

    @Test(arguments: [GatewayKind.standalone, .webapp]) func readsTheServersCommands(_ kind: GatewayKind) async throws {
        try await withGateway(kind) { rig in
            let (m, a) = try await rig.signedIn()
            await m.loadCommands(a)
            let all = try #require(a.commands)
            #expect(all.map(\.name) == ["status", "reasoning", "plan", "draft", "short", "gone", "notes", "unused"])
            let reasoning = try #require(all.first { $0.name == "reasoning" })
            #expect(reasoning.detail == "Set the effort" && reasoning.hint == "[low|high]" && reasoning.options == ["low", "high"])
            #expect(all[0].aliases == ["st"])
            #expect(all.first { $0.name == "notes" }?.kind == .skill)
            let c = try rig.chat(m, a)
            #expect(c.slashCommands.map(\.name).prefix(3) == ["model", "help", "status"])
        }
    }

    @Test(arguments: GatewayKind.all) func showsWhatACommandSays(_ kind: GatewayKind) async throws {
        try await withGateway(kind) { rig in
            let (m, a) = try await rig.signedIn()
            let c = try rig.chat(m, a)
            let note = try await run("/status", in: c)
            #expect(note.command?.failed == false && !note.text.isEmpty && !note.text.contains("\u{1B}"), "\(note.text)")
            #expect(c.draftText.isEmpty && !c.isBusy && c.sessionID != nil)
            if kind != .live {
                #expect(note.text == "Status: idle")
                #expect(try await run("/short", in: c).text == "Status: idle")
                #expect(try await run("/st", in: c).text == "Status: idle")
            }
            // It stays where it was said as the chat goes on.
            c.draftText = "hello there"
            c.send()
            try await rig.done(c)
            await c.sync()
            #expect(c.items.first?.command != nil && c.items.last?.role == .assistant)
            let after = try await run("/status", in: c)
            #expect(c.items.last?.id == after.id)
            c.draftText = "and again"
            c.send()
            try await rig.done(c)
            await c.sync()
            let order = c.items.filter { $0.role != .event }.map { $0.command != nil ? "c" : $0.role == .user ? "u" : "a" }.joined()
            #expect(order.hasSuffix("uacua"), "\(order)")
            c.removeNote(after.id)
            #expect(!c.items.contains { $0.id == after.id })
        }
    }

    @Test(arguments: [GatewayKind.standalone, .webapp]) func sendsWhatACommandStandsFor(_ kind: GatewayKind) async throws {
        try await withGateway(kind) { rig in
            let (m, a) = try await rig.signedIn()
            let c = try rig.chat(m, a)
            c.draftText = "/notes buy milk"
            c.send()
            try await eventually("sent") { c.items.contains { $0.role == .user } }
            try await rig.done(c)
            await c.sync()
            #expect(c.items.filter { $0.role == .user }.map(\.text) == ["/notes buy milk"])
            c.draftText = "/plan a trip"
            c.send()
            try await eventually("sent") { c.items.filter { $0.role == .user }.count == 2 }
            try await rig.done(c)
            await c.sync()
            #expect(c.items.filter { $0.role == .user }.map(\.text) == ["/notes buy milk", "/plan a trip"])
            #expect(c.serverMessages.contains { $0.text.hasPrefix("Write a plan") })
            #expect(c.items.contains { $0.command?.line == "/plan a trip" && $0.text == "Planning." })
            // A relaunch still shows what was typed.
            let again = rig.model()
            await again.connectAll()
            let same = try #require(again.agents.first { $0.id == a.id })
            await again.refresh(same)
            let reopened = try #require(again.conversation(for: .session(agent: a.id, id: c.sessionID!)))
            await reopened.loadIfNeeded()
            #expect(reopened.items.filter { $0.role == .user }.map(\.text) == ["/notes buy milk", "/plan a trip"])

            c.draftText = "/draft Sam"
            c.send()
            try await eventually("prefilled") { c.draftText == "Dear Sam" }
        }
    }

    @Test(arguments: [GatewayKind.standalone, .webapp]) func explainsWhatCannotRun(_ kind: GatewayKind) async throws {
        try await withGateway(kind) { rig in
            let (m, a) = try await rig.signedIn()
            let c = try rig.chat(m, a)
            let unknown = try await run("/nonsense here", in: c)
            #expect(unknown.command?.failed == true && unknown.command?.sendable == true)
            #expect(c.sessionID == nil)
            let terminal = try await run("/skin dark", in: c)
            #expect(terminal.text.contains("terminal"))
            let refused = try await run("/gone", in: c)
            #expect(refused.command?.failed == true && refused.text.contains("/gone"), "\(refused.text)")
            // It may have been a message after all.
            c.sendAsMessage(unknown)
            try await rig.done(c)
            #expect(c.items.contains { $0.role == .user && $0.text == "/nonsense here" })
            // Paths never were commands.
            c.draftText = "/usr/local is full"
            c.send()
            try await rig.done(c)
            await c.sync()
            #expect(c.items.contains { $0.role == .user && $0.text == "/usr/local is full" })
        }
    }

    @Test(arguments: GatewayKind.all) func takesBackAndRetries(_ kind: GatewayKind) async throws {
        try await withGateway(kind) { rig in
            let (m, a) = try await rig.signedIn()
            let c = try rig.chat(m, a)
            for text in ["first message", "second message"] {
                c.draftText = text
                c.send()
                try await rig.done(c)
            }
            await c.sync()
            let reply = try #require(c.serverMessages.last?.id)
            c.draftText = "/retry"
            c.send()
            try await eventually("it should be sent again", within: 30) {
                !c.isBusy && c.serverMessages.last?.role == "assistant" && c.serverMessages.last?.id != reply
            }
            try await rig.done(c)
            await c.sync()
            #expect(c.items.filter { $0.role == .user }.map(\.text) == ["first message", "second message"])
            #expect(c.items.last?.role == .assistant)
            c.draftText = "/undo"
            c.send()
            try await eventually("it should be taken back", within: 30) { c.items.filter { $0.role == .user }.map(\.text) == ["first message"] }
            #expect(c.draftText == "second message")
            #expect(c.items.allSatisfy { $0.command == nil }, "\(c.items.map(\.text))")
        }
    }

    @Test(arguments: GatewayKind.all) func compresses(_ kind: GatewayKind) async throws {
        try await withGateway(kind) { rig in
            let (m, a) = try await rig.signedIn()
            let c = try rig.chat(m, a)
            c.draftText = "something to remember"
            c.send()
            try await rig.done(c)
            let note = try await run("/compress", in: c)
            #expect(note.command?.failed == false && !note.text.isEmpty, "\(note.text)")
            #expect(c.items.contains { $0.role == .user })
            c.draftText = "still here?"
            c.send()
            try await rig.done(c)
        }
    }

    @Test(arguments: [GatewayKind.standalone, .webapp]) func cohortsOwnCommands(_ kind: GatewayKind) async throws {
        try await withGateway(kind) { rig in
            let (m, a) = try await rig.signedIn()
            let c = try rig.chat(m, a)
            #expect(try await run("/model mock-2", in: c).text.contains("mock-2"))
            #expect(c.model?.model == "mock-2")
            #expect(try await run("/model nothing", in: c).command?.failed == true)
            c.draftText = "hello"
            c.send()
            try await rig.done(c)
            await m.refresh(a)
            c.draftText = "/title Groceries"
            c.send()
            try await eventually("renamed") { c.session?.title == "Groceries" }
            let help = try await run("/help", in: c)
            #expect(help.text.contains("/compress") && help.text.contains("/status") && help.text.contains("/notes") && !help.text.contains("/unused"))
            c.draftText = "/new"
            c.send()
            try await eventually("a new chat") { m.conversation(for: m.selection).map { $0 !== c && $0.sessionID == nil } == true }
        }
    }

    /// With an API key only Cohort's own commands exist; the rest is text, as it always was.
    @Test func withAnApiKey() async throws {
        let mock = try await Mock()
        defer { mock.shutDown() }
        let (m, a) = try await mock.app(showing: nil)
        await m.loadCommands(a)
        #expect(a.commands == [])
        m.startNewChat(in: a)
        let c = try #require(a.draft)
        c.draftText = "/status"
        #expect(c.typedCommand == nil)
        c.draftText = "/help"
        #expect(c.typedCommand != nil)
        #expect(!c.slashCommands.contains { ["undo", "compress"].contains($0.name) })
    }

    /// Hermes lists a kept message beside its copy, and folds the summary into one it keeps.
    @Test func compactedChatsShowEachMessageOnce() {
        let at = Date(timeIntervalSince1970: 1_790_000_000)
        func row(_ role: String, _ text: String, _ id: String, _ offset: Double) -> HermesMessage {
            HermesMessage(role: role, text: text, timestamp: at.addingTimeInterval(offset), id: id)
        }
        let items = ConversationState.items(from: [
            row("user", "one ", "9", 0), row("user", "one", "1", 0),
            row("assistant", "[PRIOR CONTEXT — for reference only; not a new message]\nfirst reply\n\n[END OF PRIOR CONTEXT — COMPACTION SUMMARY BELOW]\n\n"
                + "[CONTEXT COMPACTION — REFERENCE ONLY] lots", "10", 1),
            row("user", "one", "3", 2), row("assistant", "second reply", "4", 3),
        ])
        #expect(items.map(\.text) == ["one", "first reply", "one", "second reply"])
        #expect(GatewayFraming.withoutSummary("[CONTEXT COMPACTION — REFERENCE ONLY] x\n--- END OF CONTEXT SUMMARY — respond below ---\n\nhello") == "hello")
    }

    @Test func skillMessagesShowWhatWasTyped() {
        let one = "[IMPORTANT: The user has invoked the \"work\" skill, indicating X. The full skill content is loaded below.]\n\nBody\n\n"
            + "The user has provided the following instruction alongside the skill invocation: fix\nthe leak\n\n[Runtime note: now]"
        #expect(MessageWrapper.parse(one).body == "/work fix\nthe leak")
        #expect(MessageWrapper.parse("[IMPORTANT: The user has invoked the \"work\" skill, X.]\n\nBody").body == "/work")
        let two = "[IMPORTANT: The user has invoked the \"/clean /work\" skill bundle, X.]\nUser instruction: tidy up\n\n[Loaded as part of the a]\nBody"
        #expect(MessageWrapper.parse(two).body == "/clean /work tidy up")
        #expect(MessageWrapper.parse("[IMPORTANT: read this]").body == "[IMPORTANT: read this]")
    }
}

@Suite(.serialized) struct MiniChatTests {
    @Test func recordsTheKeysYouLetGoOf() {
        var r = HotKeyRecording()
        #expect(r.flagsChanged([.option]) == .continues)
        #expect(r.keys == ["⌥"])
        #expect(r.flagsChanged([.option, .command]) == .continues)
        #expect(r.keys == ["⌥", "⌘"])
        #expect(r.keyDown(UInt16(kVK_Space), [.option, .command]) == .continues)
        #expect(r.keys == ["⌥", "⌘", "Space"])
        #expect(r.keyUp(UInt16(kVK_Space)) == .continues)
        #expect(r.flagsChanged([.option]) == .continues)
        #expect(r.keys == ["⌥", "⌘", "Space"])
        #expect(r.flagsChanged([]) == .done(HotKey(keyCode: UInt16(kVK_Space), modifiers: [.option, .command])))
    }

    @Test func recordingForgivesOrderAndChangesOfMind() {
        // macOS never reports the key-up of a key held with ⌘.
        var r = HotKeyRecording()
        _ = r.keyDown(UInt16(kVK_ANSI_K), [.command, .shift])
        #expect(r.flagsChanged([]) == .done(HotKey(keyCode: UInt16(kVK_ANSI_K), modifiers: [.command, .shift])))
        // The last key pressed before letting go is the one.
        r = HotKeyRecording()
        _ = r.keyDown(UInt16(kVK_ANSI_A), [.control])
        _ = r.keyUp(UInt16(kVK_ANSI_A))
        _ = r.keyDown(UInt16(kVK_ANSI_B), [.control])
        #expect(r.flagsChanged([]) == .done(HotKey(keyCode: UInt16(kVK_ANSI_B), modifiers: [.control])))
        // Modifiers alone are nothing yet.
        r = HotKeyRecording()
        _ = r.flagsChanged([.command])
        #expect(r.flagsChanged([]) == .continues)
        // A function key stands alone.
        _ = r.keyDown(UInt16(kVK_F5), [.function])
        #expect(r.keyUp(UInt16(kVK_F5)) == .done(HotKey(keyCode: UInt16(kVK_F5), modifiers: [])))
        // Esc is the way out, unless it's part of something.
        r = HotKeyRecording()
        #expect(r.keyDown(UInt16(kVK_Escape), []) == .cancelled)
        #expect(r.keyDown(UInt16(kVK_Escape), [.command]) == .continues)
    }

    @Test func refusesKeysYouNeedForTyping() {
        #expect(HotKey(keyCode: UInt16(kVK_ANSI_A), modifiers: []).needsModifier)
        #expect(HotKey(keyCode: UInt16(kVK_ANSI_A), modifiers: [.shift]).needsModifier)
        #expect(!HotKey(keyCode: UInt16(kVK_Space), modifiers: [.option]).needsModifier)
        #expect(!HotKey(keyCode: UInt16(kVK_F5), modifiers: []).needsModifier)
        #expect(HotKey(keyCode: UInt16(kVK_Space), modifiers: [.command, .control]).display == "⌃⌘Space")
    }

    @Test func startsAChatAndLeavesYourDraftAlone() async throws {
        try await withGateway(.webapp) { rig in
            let (m, a) = try await rig.signedIn()
            var shown = 0
            m.showMainWindow = { shown += 1 }
            let typing = try rig.chat(m, a)
            typing.draftText = "half a thought"
            let mini = MiniChat(model: m)
            mini.choose(a)
            mini.text = "  quick question "
            mini.send()
            #expect(shown == 1 && mini.text.isEmpty)
            let c = try #require(m.conversation(for: m.selection))
            #expect(c !== typing && c.isBusy)
            try await rig.done(c)
            #expect(m.selection == .session(agent: a.id, id: c.sessionID!))
            #expect(m.conversation(for: .agent(a.id)) === typing && typing.draftText == "half a thought")
            // The bot and the shortcut are remembered.
            #expect(MiniChat(model: m).bot === a)
            mini.text = "  "
            mini.send()
            #expect(shown == 1)
        }
    }

    @Test func aMessageWaitsForABotThatCannotBeReached() async throws {
        try await withGateway(.webapp) { rig in
            let (m, a) = try await rig.signedIn()
            a.server = nil
            m.startChat(in: a, sending: "for later")
            #expect(m.conversation(for: m.selection)?.draftText == "for later")
        }
    }

    @Test func runsACommandInANewChat() async throws {
        try await withGateway(.webapp) { rig in
            let (m, a) = try await rig.signedIn()
            await m.loadCommands(a)
            #expect(Set(SlashCommand.available(a, in: nil).filter { $0.kind == .app }.map(\.name)) == ["model"])
            let c = m.startChat(in: a, sending: "/status")
            try await eventually("it should answer") { c.items.first?.text == "Status: idle" }
        }
    }
}

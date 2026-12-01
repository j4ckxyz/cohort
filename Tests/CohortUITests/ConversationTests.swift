import AppKit
import Foundation
import HermesKit
import Testing
@testable import CohortUI

/// Numbers refer to the bugs in TODO.md.
@Suite struct ConversationTests {
    private func open(_ mock: Mock, _ session: String = Mock.chat) async throws -> (AppModel, AgentState, ConversationState) {
        let (model, agent) = try await mock.app(showing: session)
        let c = try #require(model.conversation(for: model.selection))
        await c.opened()
        return (model, agent, c)
    }

    // MARK: 1 – rejected sends

    @Test func rejectedSendKeepsTheMessageAndRetrySendsThatMessage() async throws {
        try await withMock(["reject_runs": 1]) { mock in
            let (_, _, c) = try await open(mock)
            let before = c.items.count
            c.draftText = "please don't lose me"
            c.send()
            try await c.settled()
            #expect(c.failure != nil)
            #expect(c.count(of: "please don't lose me") == 1)
            #expect(c.items.last?.failure != nil)
            await c.sync()
            #expect(c.count(of: "please don't lose me") == 1, "a later sync must not drop it either")
            c.draftText = "something else being typed"
            c.retry()
            try await c.settled()
            #expect(c.failure == nil)
            #expect(c.count(of: "please don't lose me") == 1)
            #expect(c.items.allSatisfy { $0.failure == nil && !$0.isLocal })
            #expect(c.items.count == before + 2)
            #expect(c.draftText == "something else being typed")
            #expect(try await mock.log("runs").count == 1)
        }
    }

    @Test func undeliveredMessageCanBeRetriedOrDeletedLater() async throws {
        try await withMock(["reject_runs": 2]) { mock in
            let (_, _, c) = try await open(mock)
            c.send("first")
            try await c.settled()
            c.send("second")
            try await c.settled()
            #expect(c.items.suffix(2).map(\.text) == ["first", "second"])
            c.send("third")
            try await c.settled()
            #expect(c.failure == nil)
            #expect(c.count(of: "first") == 1 && c.count(of: "second") == 1 && c.count(of: "third") == 1)
            let second = try #require(c.items.first { $0.text == "second" })
            c.discard(second.id)
            #expect(c.count(of: "second") == 0)
            let first = try #require(c.items.first { $0.text == "first" })
            c.retry(first.id)
            try await c.settled()
            #expect(c.count(of: "first") == 1)
            #expect(c.items.allSatisfy { !$0.isLocal })
        }
    }

    @Test func failedMessageDoesNotClaimAnOlderIdenticalOne() async throws {
        try await withMock { mock in
            let (_, _, c) = try await open(mock)
            c.send("yes")
            try await c.settled()
            try await mock.set(["reject_runs": 1])
            c.send("yes")
            try await c.settled()
            #expect(c.count(of: "yes") == 2)
            #expect(c.items.last?.failure != nil)
        }
    }

    @Test func retryWithAPartialReplyOnScreenSendsAgain() async throws {
        try await withMock(["drop_stream": 4]) { mock in
            let (model, _, c) = try await open(mock)
            model.appearance.backgroundReplies = false
            c.send("tell me more")
            try await c.settled()
            #expect(c.items.last?.role == .assistant)
            #expect(c.canRetry)
            try await mock.set(["drop_stream": 0])
            c.retry()
            try await c.settled()
            #expect(c.failure == nil)
            #expect(c.count(of: "tell me more") == 1)
        }
    }

    // MARK: 2 – long turns

    @Test func turnOfManyToolCallsKeepsTheMessage() async throws {
        try await withMock(["tool_calls": 130]) { mock in
            let (_, _, c) = try await open(mock)
            c.send("do a lot of work")
            try await c.settled()
            #expect(c.count(of: "do a lot of work") == 1)
            #expect(c.items.last?.tools.count == 130)
            #expect(c.items.allSatisfy { !$0.isLocal })
            #expect(c.userTexts.contains { $0.hasPrefix("Can you find a cabin") })
        }
    }

    // MARK: 3 – dropped streams

    @Test func droppedStreamIsAnInterruptionAndKeepsWhatArrived() async throws {
        try await withMock(["drop_stream": 4]) { mock in
            let (model, _, c) = try await open(mock)
            model.appearance.backgroundReplies = false
            c.send("hello there")
            try await c.settled()
            guard case .interrupted = c.failure else { Issue.record("\(String(describing: c.failure))"); return }
            #expect(c.count(of: "hello there") == 1)
            #expect(c.items.last?.text.contains("You said") == true)
            #expect(c.items.last?.isStreaming == false)
            await c.sync()
            #expect(c.items.last?.text.contains("You said") == true)
        }
    }

    // MARK: 5, 6 – history and a live reply

    @Test func loadEarlierMidReplyKeepsTheMessageAndReply() async throws {
        try await withMock { mock in
            for i in 0..<230 { try await mock.say("old \(i)", in: Mock.chat) }
            try await mock.set(["hold_run": true])
            let (_, _, c) = try await open(mock)
            #expect(c.hasEarlier)
            c.send("while you work")
            try await eventually("the run should start") { c.runID != nil }
            await c.loadEarlier()
            #expect(c.count(of: "while you work") == 1)
            #expect(c.items.last?.isStreaming == true)
            #expect(c.items.contains { $0.text == "old 0" })
            try await mock.set(["hold_run": false])
            try await c.settled()
            #expect(c.count(of: "while you work") == 1)
            #expect(c.items.allSatisfy { !$0.isLocal })
        }
    }

    @Test func sendingBeforeHistoryLoadsKeepsTheReply() async throws {
        try await withMock { mock in
            let (model, _) = try await mock.app()
            let c = try #require(model.conversation(for: model.selection))
            try await mock.set(["slow_messages": 1, "hold_run": true])
            let loading = Task { await c.loadIfNeeded() }
            try await eventually("loading should start") { c.phase == .loading }
            c.send("quick question")
            await loading.value
            #expect(c.isBusy, "history arriving must not end the turn")
            #expect(c.count(of: "quick question") == 1)
            #expect(c.items.last?.isStreaming == true)
            #expect(c.items.contains { $0.text.hasPrefix("Can you find a cabin") })
            try await mock.set(["slow_messages": 0, "hold_run": false])
            try await c.settled()
            #expect(c.count(of: "quick question") == 1)
            #expect(c.items.allSatisfy { !$0.isLocal })
        }
    }

    // MARK: 7 – lost runs

    @Test func runTheServerForgotEnds() async throws {
        try await withMock(["lose_run": true]) { mock in
            let (_, _, c) = try await open(mock)
            c.send("into the void")
            try await c.settled()
            #expect(c.failure == .runLost)
            #expect(c.count(of: "into the void") == 1)
            #expect(c.canRetry)
        }
    }

    // MARK: 10 – stop

    @Test func stopDuringSubmitStopsTheRun() async throws {
        try await withMock(["slow_submit": 1, "hold_run": true]) { mock in
            let (_, _, c) = try await open(mock)
            c.send("oops")
            try await eventually("the submit should arrive") { try await mock.log("runs").count == 1 }
            c.stop()
            try await c.settled()
            #expect(try await mock.log("stops").count == 1)
            #expect(c.failure == nil)
        }
    }

    @Test func stopMidRunStopsIt() async throws {
        try await withMock(["hold_run": true]) { mock in
            let (_, _, c) = try await open(mock)
            c.send("long job")
            try await eventually("the run should start") { c.canSteer }
            c.stop()
            try await c.settled()
            try await eventually("the stop should arrive") { try await mock.log("stops").count == 1 }
            #expect(c.failure == nil)
            #expect(c.count(of: "long job") == 1)
        }
    }

    // MARK: 14 – non-streaming servers

    @Test func slowNonStreamingTurnIsNotCutOffAtTheUsualTimeout() async throws {
        try await withMock(["slow_chat": 33], arguments: ["--no-stream", "--no-runs"]) { mock in
            let (_, agent, c) = try await open(mock)
            #expect(agent.server?.tier == .sessionsNoStreaming)
            c.send("think hard")
            try await eventually("the turn should end", within: 60) { !c.isBusy }
            #expect(c.failure == nil)
            #expect(c.count(of: "think hard") == 1)
        }
    }

    // MARK: 15 – unknown runs, interruptions, truncated replays

    @Test func unknownRunHoldsTheChatUntilAcknowledged() async throws {
        try await withMock(["unknown_run": true]) { mock in
            let (_, _, c) = try await open(mock)
            c.send("did you finish?")
            try await c.settled()
            #expect(c.failure == .runUnknown)
            #expect(c.count(of: "did you finish?") == 1)
            try await mock.set(["unknown_run": false])
            await c.continueAfterUnknownRun()
            #expect(c.failure == nil)
            #expect(try await mock.log("resolved").count == 1)
            c.send("carry on")
            try await c.settled()
            #expect(c.failure == nil)
        }
    }

    @Test func sendingAfterAnUnknownRunAcknowledgesItFirst() async throws {
        try await withMock(["unknown_run": true]) { mock in
            let (_, _, c) = try await open(mock)
            c.send("one")
            try await c.settled()
            try await mock.set(["unknown_run": false])
            c.send("two")
            try await c.settled()
            #expect(c.failure == nil)
            #expect(try await mock.log("resolved").count == 1)
        }
    }

    @Test func truncatedReplayStillEndsWithTheWholeReply() async throws {
        try await withMock(["truncate_replay": true]) { mock in
            let (_, _, c) = try await open(mock)
            c.send("hi")
            try await c.settled()
            #expect(c.failure == nil)
            #expect(c.items.last?.text.hasSuffix("inline code`.") == true)
        }
    }

    // MARK: 24 – attachments

    @Test func twoFilesAtOnceStayWithinTheTextLimit() async throws {
        try await withMock { mock in
            let (_, _, c) = try await open(mock)
            let dir = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: dir) }
            let urls = ["a.txt", "b.txt"].map { dir.appending(path: $0) }
            for url in urls { try String(repeating: "word ", count: 9_000).write(to: url, atomically: true, encoding: .utf8) }
            for url in urls { c.attach([url]) }
            try await eventually("the files should load") { c.attachmentsLoading == 0 }
            let text = ConversationState.compose("hi", c.draftAttachments).text
            #expect(OutgoingMessage.length(text) <= OutgoingMessage.maxTextLength)
        }
    }

    @Test func messageOverTheLimitStaysInTheComposer() async throws {
        try await withMock { mock in
            let (_, _, c) = try await open(mock)
            let long = String(repeating: "x", count: OutgoingMessage.maxTextLength + 1)
            c.draftText = long
            c.send()
            #expect(!c.isBusy)
            #expect(c.draftText == long)
            #expect(c.attachmentError != nil)
        }
    }

    // MARK: Read-only chats (section 2)

    @Test func foreignChatsAreReadOnlyWhereTheServerEnforcesIt() async throws {
        try await withMock(["enforce_origin": true]) { mock in
            let (model, agent, c) = try await open(mock, Mock.discord)
            #expect(c.isReadOnly && !c.items.isEmpty)
            c.draftText = "hello discord"
            #expect(!c.canSend)
            model.startNewChat(carrying: c)
            let draft = try #require(model.conversation(for: .agent(agent.id)))
            #expect(draft !== c && draft.draftText == "hello discord" && c.draftText.isEmpty)
            draft.send()
            try await draft.settled()
            #expect(draft.failure == nil && draft.sessionID != nil && !draft.isReadOnly)
        }
    }

    @Test func olderServersKeepTheirChatsWritable() async throws {
        try await withMock { mock in
            let (_, _, c) = try await open(mock, Mock.discord)
            #expect(!c.isReadOnly)
            c.send("hello discord")
            try await c.settled()
            #expect(c.failure == nil)
        }
    }

    @Test(arguments: [false, true]) func refusalNobodyExpectedKeepsTheMessage(late: Bool) async throws {
        try await withMock { mock in
            let (model, agent, c) = try await open(mock, Mock.discord)
            // The server changed its mind after we connected (an update, say).
            try await mock.set(["enforce_origin": true, "late_refusal": late])
            model.appearance.backgroundReplies = !late
            c.send("don't lose this")
            try await c.settled()
            #expect(c.failure == .readOnlyChat)
            #expect(c.isReadOnly && !c.canRetry)
            #expect(c.count(of: "don't lose this") == 1)
            #expect(c.items.last?.failure == .readOnlyChat)
            model.startNewChat(carrying: c)
            #expect(model.conversation(for: .agent(agent.id))?.draftText == "don't lose this")
            #expect(c.count(of: "don't lose this") == 0)
        }
    }

    // MARK: Features (section 4)

    @Test(arguments: ["once", "deny"]) func approvalIsAskedAndAnswered(choice: String) async throws {
        try await withMock(["approval": true]) { mock in
            let (_, _, c) = try await open(mock)
            c.send("clean up")
            try await eventually("the approval should show") { c.prompts.count == 1 }
            #expect(c.prompts[0].kind == .approval && c.prompts[0].command == "rm -rf build")
            c.answer(c.prompts[0], with: choice)
            try await c.settled()
            #expect(c.prompts.isEmpty && c.promptError == nil)
            #expect(try await mock.log("approvals") as? [String] == [choice])
        }
    }

    @Test func questionFoundByPollingIsAnswered() async throws {
        try await withMock(["clarify": true, "enforce_origin": true]) { mock in
            let (_, _, c) = try await open(mock)
            c.send("paint it")
            try await eventually("the question should show") { c.prompts.count == 1 }
            #expect(c.prompts[0].text == "Which colour?" && c.prompts[0].choices == ["Red", "Blue"])
            c.answer(c.prompts[0], with: "Blue")
            try await c.settled()
            #expect(try await mock.log("answers") as? [String] == ["Blue"])
        }
    }

    @Test func steeringReachesTheRun() async throws {
        try await withMock(["hold_run": true]) { mock in
            let (_, _, c) = try await open(mock)
            c.send("write a report")
            try await eventually("the run should start") { c.canSteer }
            c.draftText = "keep it short"
            c.send()
            try await eventually("the steer should show") { c.count(of: "keep it short") == 1 }
            #expect(c.draftText.isEmpty)
            #expect(try await mock.log("steers") as? [String] == ["keep it short"])
            c.stop()
            try await c.settled()
        }
    }

    @Test func undeliveredSteerComesBackToTheComposer() async throws {
        try await withMock(["hold_run": true, "pending_steer": "keep it short"]) { mock in
            let (_, _, c) = try await open(mock)
            c.send("write a report")
            try await eventually("the run should start") { c.canSteer }
            c.draftText = "keep it short"
            c.send()
            try await eventually("the steer should show") { c.count(of: "keep it short") == 1 }
            try await mock.set(["hold_run": false])
            try await c.settled()
            #expect(c.draftText == "keep it short")
            #expect(c.count(of: "keep it short") == 0)
        }
    }

    @Test func modelChoiceIsLockedAndSentWithRuns() async throws {
        try await withMock { mock in
            let (model, agent, c) = try await open(mock)
            await model.loadModelOptions(agent)
            #expect(agent.modelOptions?.providers.count == 3)
            c.setModel(ModelChoice(provider: "nous", model: "hermes-4-mini", effort: "low"))
            try await eventually("the lock should arrive") { try await mock.log("model").count == 1 }
            c.send("hi")
            try await c.settled()
            let run = try #require(try await mock.log("runs").first as? [String: Any])
            #expect(run["model"] as? String == "hermes-4-mini")
            #expect(model.chosenModel(agent, sessionID: Mock.chat)?.effort == "low")
        }
    }

    @Test func modelPickedInANewChatAppliesOnceItExists() async throws {
        try await withMock { mock in
            let (model, agent) = try await mock.app()
            model.startNewChat(in: agent)
            let c = try #require(model.conversation(for: model.selection))
            c.setModel(ModelChoice(provider: "nous", model: "hermes-4-mini"))
            c.send("hi")
            try await c.settled()
            #expect(c.failure == nil)
            #expect(try await mock.log("model").count == 1)
        }
    }
}

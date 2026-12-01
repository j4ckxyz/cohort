import AppKit
import Foundation
@testable import HermesKit
import Testing
@testable import CohortUI

/// Sending files of any kind.
@Suite(.serialized) struct UploadTests {
    private func folder() throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appending(path: "Uploads-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func write(_ name: String, _ data: Data, in dir: URL) throws -> URL {
        let url = dir.appending(path: name)
        try data.write(to: url)
        return url
    }

    private func attach(_ c: ConversationState, _ urls: [URL]) async throws {
        c.attach(urls)
        try await eventually("the files should load", within: 30) { c.attachmentsLoading == 0 }
    }

    /// Have the transcript's own copy of your messages.
    private func read(_ c: ConversationState, _ count: Int) async throws {
        try await eventually("the transcript should have it") {
            await c.sync()
            return c.shownMessages.count { $0.role == "user" } == count
        }
    }

    @discardableResult
    private func set(_ rig: Rig, _ values: [String: Any]) async throws -> [String: Any] {
        var r = URLRequest(url: URL(string: rig.url + "/_mock/set")!)
        r.httpMethod = "POST"
        r.httpBody = try JSONSerialization.data(withJSONObject: values)
        return try JSONSerialization.jsonObject(with: try await URLSession.shared.data(for: r).0) as? [String: Any] ?? [:]
    }

    private let binary = Data([0x50, 0x4B, 3, 4, 0, 0, 1, 2, 0xFF, 0, 0x0D, 0x0A, 0x2D, 0x2D])

    /// Also run against a real server, so it takes back what it made there.
    @Test(arguments: GatewayKind.all) func anyFileArrivesAsItIs(_ kind: GatewayKind) async throws {
        try await withGateway(kind) { rig in
            let (m, a) = try await rig.signedIn()
            let c = try rig.chat(m, a)
            let dir = try folder()
            defer { try? FileManager.default.removeItem(at: dir) }
            let files: [(String, Data)] = [("my archive (1).zip", binary), ("sound's [live].mp3", Data("ID3".utf8) + Data(count: 900)),
                                           ("clip.mov", Data(count: 300_000)), ("Makefile", Data("all:\n".utf8)), ("文書.pdf", Data("%PDF-1.4\0".utf8)),
                                           ("empty.bin", Data()), ("tool", Data([0xCF, 0xFA, 0xED, 0xFE, 0, 0]))]
            try await attach(c, try files.map { try write($0.0, $0.1, in: dir) })
            #expect(c.attachmentError == nil)
            #expect(c.draftAttachments.map(\.name) == files.map(\.0))
            c.draftText = "Cohort test files"
            c.send()
            let mine = try #require(c.items.first { $0.role == .user })
            #expect(mine.media.count == files.count, "shown while they upload")
            try await rig.done(c)
            #expect(c.failure == nil, "\(String(describing: c.failure))")
            try await read(c, 1)
            #expect(c.shownMessages.contains { $0.role == "user" && $0.text.contains("--- Attached Context ---") })
            let sent = c.items.filter { $0.role == .user }
            #expect(sent.count == 1 && sent.first?.text == "Cohort test files", "\(sent.map(\.text))")
            #expect(sent.first?.media.count == files.count, "\(String(describing: sent.first?.media))")
            // The agent was told about each, and what's there is what was sent.
            for (ref, file) in zip(sent.first?.media ?? [], files) {
                guard case .serverFile(let path, _) = ref else { Issue.record("\(ref)"); continue }
                let back = try await a.client.file(atPath: path)
                #expect(try Data(contentsOf: back) == file.1, "\(file.0)")
                try? FileManager.default.removeItem(at: back)
            }
            // Again without words.
            try await attach(c, [try write("again.zip", binary, in: dir)])
            c.send()
            try await rig.done(c)
            try await read(c, 2)
            #expect(c.items.filter { $0.role == .user }.count == 2)
            #expect(c.items.last { $0.role == .user }?.text == "")
            await m.deleteSession(a, try #require(c.session))
        }
    }

    @Test(arguments: [true, false]) func aWebappTakesThemEitherWay(_ route: Bool) async throws {
        try await withGateway(.webapp) { rig in
            try await set(rig, ["upload_route": route])
            let (m, a) = try await rig.signedIn()
            let c = try rig.chat(m, a)
            let dir = try folder()
            try await attach(c, [try write("a.zip", Data(count: 2 << 20) + binary, in: dir), try write("b.zip", binary, in: dir)])
            c.send()
            try await rig.done(c)
            #expect(c.failure == nil)
            #expect(try await set(rig, [:])["files_taken"] as? [String] == [route ? "request" : "socket", "socket"])
        }
    }

    @Test func largeFilesGoOverTheSocket() async throws {
        try await withGateway(.webapp) { rig in
            let (m, a) = try await rig.signedIn()
            let c = try rig.chat(m, a)
            let dir = try folder()
            defer { try? FileManager.default.removeItem(at: dir) }
            let data = Data((0..<(17 << 20)).map { UInt8(truncatingIfNeeded: $0 &* 31) })
            try await attach(c, [try write("big.bin", data, in: dir)])
            c.send()
            try await eventually("it should arrive", within: 60) { !c.isBusy }
            #expect(c.failure == nil, "\(String(describing: c.failure))")
            guard case .serverFile(let path, _)? = c.items.first?.media.first else { Issue.record("no file"); return }
            #expect(try Data(contentsOf: try await a.client.file(atPath: path)) == data)
            #expect(try await set(rig, [:])["files_taken"] as? [String] == ["socket"])
        }
    }

    /// What got through isn't sent twice, and nothing that was attached is left out.
    @Test(arguments: [GatewayKind.standalone, .webapp]) func retryPicksUpWhereItStopped(_ kind: GatewayKind) async throws {
        try await withGateway(kind) { rig in
            let (m, a) = try await rig.signedIn()
            let c = try rig.chat(m, a)
            let dir = try folder()
            try await attach(c, [try write("one.zip", binary, in: dir), try write("two.zip", binary, in: dir)])
            let copies = c.draftAttachments.compactMap(\.upload?.url)
            #expect(copies.count == 2 && copies.allSatisfy { FileManager.default.fileExists(atPath: $0.path) })
            try await set(rig, ["refuse_files": ["two.zip"]])
            c.draftText = "both"
            c.send()
            try await eventually("it should give up", within: 30) { !c.isBusy }
            await c.sendTask?.value
            #expect(c.failure != nil && c.canRetry)
            #expect(c.items.first?.media.count == 2)
            let taken = try await set(rig, ["refuse_files": []])["files_taken"] as? [String] ?? []
            c.retry()
            #expect(c.items.first?.media.count == 2)
            try await rig.done(c)
            #expect((try await set(rig, [:])["files_taken"] as? [String])?.count == taken.count + 1)
            #expect(c.failure == nil, "\(String(describing: c.failure))")
            #expect(c.userTexts == ["both"])
            #expect(c.items.first?.media == [.serverFile(path: "/srv/hermes/attachments/one.zip", kind: .document), .serverFile(path: "/srv/hermes/attachments/two.zip", kind: .document)],
                    "\(String(describing: c.items.first?.media))")
            // The copies go once the server has the message.
            #expect(copies.allSatisfy { !FileManager.default.fileExists(atPath: $0.path) })
        }
    }

    @Test func stoppingWhileItUploadsSendsNothing() async throws {
        try await withGateway(.webapp) { rig in
            let (m, a) = try await rig.signedIn()
            let c = try rig.chat(m, a)
            let dir = try folder()
            try await attach(c, [try write("a.zip", Data(count: 3 << 20), in: dir)])
            try await set(rig, ["slow_files": 1.5])
            c.draftText = "never mind"
            c.send()
            try await eventually("it should say so") { c.activity == "Sending a.zip…" }
            c.stop()
            try await eventually("it should stop") { !c.isBusy }
            try await Task.sleep(for: .seconds(2))
            #expect(try await set(rig, [:])["files_taken"] as? [String] == [])
            await c.sync()
            #expect(c.items.allSatisfy { $0.role != .assistant })
        }
    }

    @Test func aFailedUploadSaysWhatFailed() async throws {
        try await withGateway(.webapp) { rig in
            let (m, a) = try await rig.signedIn()
            let c = try rig.chat(m, a)
            let dir = try folder()
            try await set(rig, ["refuse_files": ["a.zip"]])
            try await attach(c, [try write("a.zip", binary, in: dir)])
            c.send()
            try await eventually("it should give up", within: 20) { !c.isBusy }
            #expect(c.failure?.fullMessage.contains("couldn’t save “a.zip”") == true, "\(c.failure?.fullMessage ?? "")")
            try await set(rig, ["refuse_files": []])
            c.retry()
            try await rig.done(c)
            #expect(c.items.first?.media.count == 1 && c.failure == nil)
        }
    }

    @Test func longTextIsNotPutInTheConversation() async throws {
        try await withGateway(.webapp) { rig in
            let (m, a) = try await rig.signedIn()
            let c = try rig.chat(m, a)
            let dir = try folder()
            try await attach(c, [try write("long.log", Data(String(repeating: "line\n", count: 30_000).utf8), in: dir)])
            try await attach(c, [try write("short.txt", Data("hi there".utf8), in: dir)])
            c.draftText = "look"
            c.send()
            try await rig.done(c)
            try await read(c, 1)
            let raw = try #require(c.shownMessages.first { $0.role == "user" }?.text)
            #expect(raw.contains("[The user sent a text document: 'long.log'. It is saved at: /srv/hermes/attachments/long.log. Its content is not inlined"))
            #expect(raw.contains("hi there") && !raw.contains("line\nline"))
            #expect(c.items.first?.text == "look")
            #expect(Set(c.items.first?.media ?? []) == [.serverFile(path: "/srv/hermes/attachments/long.log", kind: .document),
                                                        .serverFile(path: "/srv/hermes/attachments/short.txt", kind: .document)], "\(String(describing: c.items.first))")
        }
    }

    @Test func foldersGoAsZips() async throws {
        try await withGateway(.webapp) { rig in
            let (m, a) = try await rig.signedIn()
            let c = try rig.chat(m, a)
            let dir = try folder().appending(path: "My Project")
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            _ = try write("a.txt", Data("a".utf8), in: dir)
            try await attach(c, [dir])
            #expect(c.attachmentError == nil)
            #expect(c.draftAttachments.map(\.name) == ["My Project.zip"])
            let copy = try #require(c.draftAttachments.first?.upload?.url)
            #expect(try Data(contentsOf: copy).prefix(2) == Data("PK".utf8))
            // Taken out again, it leaves nothing behind.
            c.removeAttachment(c.draftAttachments[0].id)
            #expect(!FileManager.default.fileExists(atPath: copy.path))
        }
    }

    @Test func tooLargeIsRefusedBeforeItIsCopied() async throws {
        try await withGateway(.webapp) { rig in
            let (m, a) = try await rig.signedIn()
            let c = try rig.chat(m, a)
            let dir = try folder()
            defer { try? FileManager.default.removeItem(at: dir) }
            let url = try write("huge.mov", Data(), in: dir)
            let h = try FileHandle(forWritingTo: url)
            try h.truncate(atOffset: UInt64(OutgoingMessage.maxFileBytes) + 1)
            try h.close()
            try await attach(c, [url])
            #expect(c.draftAttachments.isEmpty)
            #expect(c.attachmentError?.contains("the limit is 100 MB") == true, "\(c.attachmentError ?? "")")
        }
    }

    @Test func picturesStillGoToTheModel() async throws {
        try await withGateway(.webapp) { rig in
            let (m, a) = try await rig.signedIn()
            let c = try rig.chat(m, a)
            let dir = try folder()
            let image = NSImage(size: NSSize(width: 40, height: 40), flipped: false) { r in NSColor.red.setFill(); r.fill(); return true }
            let png = NSBitmapImageRep(data: image.tiffRepresentation!)!.representation(using: .png, properties: [:])!
            try await attach(c, [try write("a.png", png, in: dir), try write("not really.png", Data("text".utf8), in: dir), try write("v.svg", Data("<svg/>".utf8), in: dir)])
            #expect(c.draftAttachments.map(\.isImage) == [true, false, false])
        }
    }

    @Test func anAPIKeySaysHowToSendMore() throws {
        let dir = try folder()
        let url = try write("a.zip", binary, in: dir)
        do {
            _ = try AttachmentLoader.load(url: url, textBudget: 10_000)
            Issue.record("should refuse")
        } catch let e as AttachmentFailure { #expect(e.reason == AttachmentLoader.needsSignIn) }
    }

    @Test func namesThatAreSafeToWriteDown() {
        #expect(OutgoingMessage.safeFileName("a`b'c\"d/e:[1].txt") == "a_b_c_d_e_(1).txt")
        #expect(OutgoingMessage.safeFileName("..") == "file")
        #expect(OutgoingMessage.safeFileName("日本語.pdf") == "日本語.pdf")
        #expect(OutgoingMessage.safeFileName(String(repeating: "語", count: 250) + ".docx").utf8.count <= 165)
        #expect(OutgoingMessage.safeFileName("a\r\nb.txt") == "a__b.txt")
        #expect(OutgoingMessage.safeFileName("👩‍👩‍👧.zip") == "👩‍👩‍👧.zip")
    }

    @Test func whatHermesAddsIsNotShown() {
        let block = "\n\n--- Attached Context ---\n\n📎 @file:`/h/attachments/a b.zip` (application/zip, 9 B) — binary file, not inlined as text.\n\n📄 @file:`/h/n.txt` (3 tokens)\n```\nhttps://x.example/p.png MEDIA:/a.png\n```"
        let warned = "\n\n--- Context Warnings ---\n- @file:`/h/x`: file not found"
        for tail in ["", block, warned, warned + block] {
            let c = MessageContent.extract("hello\n\n@file:`/h/attachments/a b.zip`\n@file:/h/n.txt" + tail)
            #expect(c.text == "hello")
            #expect(c.media == [.serverFile(path: "/h/attachments/a b.zip", kind: .document), .serverFile(path: "/h/n.txt", kind: .document)])
        }
        // Hermes' desktop app, with the file in the agent's folder.
        let c = MessageContent.extract("@file:`docs/my plan.pdf`\n\nread it\n\n--- Attached Context ---\n\n📎 @file:`docs/my plan.pdf` (application/pdf, 9 B)")
        #expect(c.text == "read it" && c.media == [.attachedFile(name: "my plan.pdf", kind: .document)])
        // Someone writing about it.
        for text in ["use @file:`/h/a.txt` inline", "@file:notes.txt", "a\n\n--- Attached Context ---\n\nmy own words"] {
            #expect(MessageContent.extract(text).text == text)
        }
        // As Hermes announces files from Discord and Telegram.
        let sent = MessageContent.extract("[The user sent a document: 'my report.pdf'. It is saved at: /h/cache/documents/doc_0123456789ab_my report.pdf. Its text is not inlined here (it's a binary format such as PDF or DOCX). To read it, extract it.]\n\nhi")
        #expect(sent.text == "hi" && sent.media == [.serverFile(path: "/h/cache/documents/doc_0123456789ab_my report.pdf", kind: .document)])
    }
}

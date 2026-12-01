import AppKit
import Foundation
import HermesKit
import Testing
@testable import CohortUI

/// Files an agent attached, which stay on the server until they're asked for.
@Suite(.serialized) struct FileTests {
    private func png(_ size: Int = 64) -> Data {
        let image = NSImage(size: NSSize(width: size, height: size), flipped: false) { r in NSColor.red.setFill(); r.fill(); return true }
        return NSBitmapImageRep(data: image.tiffRepresentation!)!.representation(using: .png, properties: [:])!
    }

    @discardableResult
    private func set(_ rig: Rig, _ values: [String: Any]) async throws -> [String: Any] {
        var r = URLRequest(url: URL(string: rig.url + "/_mock/set")!)
        r.httpMethod = "POST"
        r.httpBody = try JSONSerialization.data(withJSONObject: values)
        return try JSONSerialization.jsonObject(with: try await URLSession.shared.data(for: r).0) as? [String: Any] ?? [:]
    }

    private func put(_ rig: Rig, _ path: String, _ data: Data, _ mime: String = "image/png") async throws {
        try await set(rig, ["files": [path: [mime, data.base64EncodedString()]]])
    }

    @Test(arguments: [GatewayKind.standalone, .webapp]) func aPictureSurvivesABusyServer(_ kind: GatewayKind) async throws {
        try await withGateway(kind) { rig in
            let (m, a) = try await rig.signedIn()
            let host = a.account.endpoint.displayHost
            try await put(rig, "/home/u/a.png", png())
            try await set(rig, ["fail_files": 1])
            await m.media.fetch(path: "/home/u/a.png", host: host, from: a.client)
            #expect(m.media.capturedFile(path: "/home/u/a.png", host: host) != nil)
            #expect(m.media.problem(path: "/home/u/a.png", host: host) == nil)
        }
    }

    /// The row that asked is replaced when its reply ends.
    @Test func aPictureSurvivesItsRowGoingAway() async throws {
        try await withGateway(.webapp) { rig in
            let (m, a) = try await rig.signedIn()
            let host = a.account.endpoint.displayHost
            try await put(rig, "/home/u/b.png", png())
            try await set(rig, ["slow_files": 0.5])
            let row = Task { await m.media.fetch(path: "/home/u/b.png", host: host, from: a.client) }
            try await Task.sleep(for: .milliseconds(150))
            row.cancel()
            try await eventually("the picture should still come") { m.media.capturedFile(path: "/home/u/b.png", host: host) != nil }
            #expect(try await set(rig, [:])["files_asked"] as? Int == 1)
        }
    }

    @Test func aMissingPictureIsAskedForOnce() async throws {
        try await withGateway(.webapp) { rig in
            let (m, a) = try await rig.signedIn()
            let host = a.account.endpoint.displayHost, path = "/home/u/late.png"
            await m.media.fetch(path: path, host: host, from: a.client)
            #expect(m.media.problem(path: path, host: host) == .refused("No longer on the server"))
            await m.media.fetch(path: path, host: host, from: a.client)
            #expect(try await set(rig, [:])["files_asked"] as? Int == 1)
            // Clicking it asks again.
            try await put(rig, path, png())
            await m.media.fetch(path: path, host: host, from: a.client, again: true)
            #expect(m.media.capturedFile(path: path, host: host) != nil)
            #expect(m.media.problem(path: path, host: host) == nil)
        }
    }

    @Test func whatIsNotAPictureStaysAChip() async throws {
        try await withGateway(.webapp) { rig in
            let (m, a) = try await rig.signedIn()
            let host = a.account.endpoint.displayHost
            try await put(rig, "/home/u/fake.png", Data("<html>".utf8))
            await m.media.fetch(path: "/home/u/fake.png", host: host, from: a.client)
            #expect(m.media.capturedFile(path: "/home/u/fake.png", host: host) == nil)
            #expect(m.media.problem(path: "/home/u/fake.png", host: host) == .refused(MediaStore.notAPicture))
        }
    }

    @Test(arguments: [GatewayKind.standalone, .webapp]) func downloadsUnderTheFilesOwnName(_ kind: GatewayKind) async throws {
        try await withGateway(kind) { rig in
            let (m, a) = try await rig.signedIn()
            let host = a.account.endpoint.displayHost, path = "/home/u/cache/doc_0123456789ab_my report.pdf"
            try await put(rig, path, Data("one".utf8), "application/pdf")
            let file = try await m.media.localFile(path: path, host: host, from: a.client)
            #expect(file.lastPathComponent == "my report.pdf")
            #expect(try String(contentsOf: file, encoding: .utf8) == "one")
            // It may have changed since.
            try await put(rig, path, Data("two".utf8), "application/pdf")
            #expect(try String(contentsOf: try await m.media.localFile(path: path, host: host, from: a.client), encoding: .utf8) == "two")
            await #expect(throws: HermesError.self) { try await m.media.localFile(path: "/gone.pdf", host: host, from: a.client) }
            #expect(m.media.problem(path: "/gone.pdf", host: host) == .refused("No longer on the server"))
            #expect(!m.media.isDownloading(path: "/gone.pdf", host: host))
            // A picture that's on screen is the one you get.
            try await put(rig, "/home/u/c.png", png())
            await m.media.fetch(path: "/home/u/c.png", host: host, from: a.client)
            let shown = try await m.media.localFile(path: "/home/u/c.png", host: host, from: a.client)
            #expect(shown.lastPathComponent == "c.png")
            #expect(try Data(contentsOf: shown) == Data(contentsOf: m.media.capturedFile(path: "/home/u/c.png", host: host)!))
        }
    }

    @Test func opensOnlyWhatCannotRun() async throws {
        try await withGateway(.webapp) { rig in
            let (m, a) = try await rig.signedIn()
            @MainActor func safe(_ name: String) -> Bool { ServerFile(path: "/x/" + name, kind: .file, agent: a, model: m).isSafeToOpen }
            for name in ["a.png", "a.JPG", "a.heic", "a.pdf", "a.mp4", "a.mp3", "a.txt", "a.md", "a.csv", "a.json", "a.docx", "a.xlsx", "a.pptx", "a.rtf"] {
                #expect(safe(name), "\(name)")
            }
            for name in ["a.command", "a.sh", "a.py", "a.app", "a.pkg", "a.dmg", "a.terminal", "a.html", "a.svg", "a.webloc", "a.docm", "a.workflow", "a.scpt",
                         "a.js", "a.jar", "a.fileloc", "a.inetloc", "a.zip", "a.mobileconfig", "a", "a.unknownthing"] {
                #expect(!safe(name), "\(name)")
            }
            #expect(ServerFile(path: "/x/a.png", kind: .image, agent: a, model: m).canDownload)
        }
    }

    @Test func fileNamesStayInTheirFolder() {
        #expect(MediaStore.fileName("/a/b/../..") == "File")
        #expect(MediaStore.fileName("/") == "File")
        #expect(MediaStore.fileName("/a/img_0123456789_x.png") == "x.png")
    }
}

import Foundation

/// A file that's on its way to the server, or there.
public struct SentFile: Sendable, Hashable {
    public var name: String
    /// Where it is on the server.
    public var path: String
    /// Text too long to put in the conversation whole: the agent is only told where it is.
    public var isLongText: Bool

    public init(name: String, path: String, isLongText: Bool) {
        self.name = name
        self.path = path
        self.isLongText = isLongText
    }

    /// What the message says about it. Hermes expands an `@file:` reference where it runs: a short text file
    /// into its contents, anything else into where the agent's tools find it. It would put up to half the
    /// model's context window into the chat, and refuse the message beyond that, so long text is announced
    /// the way Hermes announces a file sent in Discord or Telegram.
    var mention: String {
        isLongText
            ? "[The user sent a text document: '\(name)'. It is saved at: \(path). Its content is not inlined here. Read the parts you need from that file before answering.]"
            : "@file:`\(path)`"
    }
}

extension OutgoingMessage {
    /// Hermes takes 256 MiB here, but holds all of it in memory more than once.
    public static let maxFileBytes = 100_000_000
    /// Text that goes into the conversation whole, for all of a message's files together.
    public static let maxInlineText = 100_000
    /// Hermes expands up to 16 references in one message.
    public static let maxFiles = 10

    /// This message with `files` named after what was typed.
    public func mentioning(_ files: [SentFile]) -> OutgoingMessage {
        guard !files.isEmpty else { return self }
        var new = self
        new.text = ([text] + [files.map(\.mention).joined(separator: "\n")]).filter { !$0.isEmpty }.joined(separator: "\n\n")
        return new
    }

    /// `name` as it may be written into a path and a message: nothing that ends a quote, a bracket or a line,
    /// and short enough for a Linux file system.
    static func safeFileName(_ name: String) -> String {
        let cleaned = String(name.unicodeScalars.map { s -> Character in
            switch s {
            case "[": "("
            case "]": ")"
            case "`", "'", "\"", "/", "\\", ":", "*", "?", "<", ">", "|": "_"
            default: s.value < 32 || s.value == 127 ? "_" : Character(s)
            }
        }).precomposedStringWithCanonicalMapping
        let ext = (cleaned as NSString).pathExtension
        var stem = ext.isEmpty ? cleaned : (cleaned as NSString).deletingPathExtension
        let room = 160 - (ext.utf8.count < 40 ? ext.utf8.count : 0)
        while stem.utf8.count > room { stem.removeLast() }
        if stem.trimmingCharacters(in: CharacterSet(charactersIn: ". ")).isEmpty { stem = "file" }
        return ext.isEmpty || ext.utf8.count >= 40 ? stem : stem + "." + ext
    }
}

extension GatewayConnection {
    /// What a webapp takes in one request (`WEBAPP_ATTACHMENT_MAX_BYTES`).
    static let maxRequestUpload = 16 << 20
    /// What goes over the socket in a moment, even on a slow connection.
    static let smallUpload = 2 << 20

    /// Put a file where the agent can use it, and say where that is.
    ///
    /// Both kinds of server take one over the socket (`file.attach`), the way Hermes' desktop app sends
    /// them. A webapp also takes up to 16 MiB as a request, like its own page does. That leaves the socket
    /// free meanwhile, and a server that pings (one not behind a local proxy does, every 20 s) can't take a
    /// frame that's still arriving for a dead connection. But it keeps only the plain letters of the name,
    /// so small files don't go that way.
    func upload(_ file: URL, name: String, profile: String, stored: String) async throws -> String {
        let live = try await attach(profile, stored)
        let safe = OutgoingMessage.safeFileName(name)
        let size = (try? file.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0
        guard size <= OutgoingMessage.maxFileBytes else { throw HermesError.server(status: 413, message: "“\(name)” is too large to send.", code: nil) }
        var params: [String: JSONValue] = ["session_id": .string(live.live), "profile": .string(profile), "name": .string(safe)]
        do {
            var answer: JSONValue?
            if dialect == .webapp, size > Self.smallUpload, size <= Self.maxRequestUpload, let receipt = try await stage(file, name: safe, profile: profile) {
                params["staged_upload"] = receipt
                answer = try await call("file.attach", params, timeout: 60)
            }
            if answer == nil {
                params["staged_upload"] = nil
                answer = try await call("file.attach", params, file: ("data_url", file), timeout: 120 + Double(size) / 50_000)
            }
            guard let path = answer?["path"].stringValue, !path.isEmpty else { throw HermesError.decoding("The gateway didn’t say where it put the file.") }
            return path
        } catch let refusal as GatewayRefusal {
            switch (refusal.code, refusal.reason) {
            case (-32601, _): throw HermesError.unsupported(feature: "sending files", serverVersion: nil)
            case (_, "storage_unavailable"): throw HermesError.server(status: 400, message: "The server couldn’t save “\(name)”. Its disk may be full.", code: nil)
            default: throw refusal.hermesError
            }
        }
    }

    /// The webapp's receipt for an upload. Nil where it has no such route.
    private func stage(_ file: URL, name: String, profile: String) async throws -> JSONValue? {
        let boundary = "cohort-\(UUID().uuidString)"
        let body = try await Task.detached {
            var b = Data("--\(boundary)\r\nContent-Disposition: form-data; name=\"file\"; filename=\"\(name)\"\r\nContent-Type: application/octet-stream\r\n\r\n".utf8)
            b.append(try Data(contentsOf: file))
            b.append(Data("\r\n--\(boundary)--\r\n".utf8))
            return b
        }.value
        do {
            let data = try await request("POST", "/api/chat/file-upload", query: [.init(name: "profile", value: profile)], timeout: 300,
                                         upload: (body, "multipart/form-data; boundary=\(boundary)"))
            return JSONValue(any: try? JSONSerialization.jsonObject(with: data))["staged_upload"].nonNull
        } catch HermesError.server(let status, _, _) where [404, 405, 413].contains(status) {
            return nil
        }
    }
}

extension JSONValue {
    var nonNull: JSONValue? { self == .null ? nil : self }
}

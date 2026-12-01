import Foundation

/// One user turn as Cohort sends it: text (which may carry inlined files) plus images.
///
/// Over a gateway, files are put on the server first and the text says where (`SentFile`).
///
/// The API server has no file endpoint. Its session chat routes accept OpenAI-style content
/// arrays with `image_url` parts (`data:image/…` URLs), and reject `file` parts. So images travel
/// as parts, and documents Cohort can read travel as text inside `<attached_file>` blocks.
public struct OutgoingMessage: Sendable, Hashable {
    public var text: String
    /// `data:image/…;base64,…` URLs.
    public var imageDataURLs: [String]

    public init(text: String, imageDataURLs: [String] = []) {
        self.text = text
        self.imageDataURLs = imageDataURLs
    }

    public var hasImages: Bool { !imageDataURLs.isEmpty }
    public var isEmpty: Bool { text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && imageDataURLs.isEmpty }

    /// The `message` / `content` value: a plain string for text-only turns (the shape every Hermes
    /// version accepts), otherwise text and `image_url` parts.
    public var content: JSONValue {
        guard hasImages else { return .string(text) }
        var parts: [JSONValue] = []
        if !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            parts.append(.object(["type": .string("text"), "text": .string(text)]))
        }
        for url in imageDataURLs {
            parts.append(.object(["type": .string("image_url"), "image_url": .object(["url": .string(url)])]))
        }
        return .array(parts)
    }

    /// Hermes caps a turn's text at 64 KiB characters and silently cuts the rest.
    public static let maxTextLength = 65_536
    /// `s`'s length as Hermes counts it (Unicode code points, not what looks like one character).
    public static func length(_ s: String) -> Int { s.unicodeScalars.count }
    public var isTooLong: Bool { Self.length(text) > Self.maxTextLength }
    /// Hermes rejects request bodies over 10 MB; leave room for JSON framing.
    public static let maxRequestBytes = 9_500_000

    /// Wrap a document's text so the agent knows what it is and Cohort can show it as a chip later.
    public static func attachedFileBlock(name: String, body: String, note: String? = nil) -> String {
        let safeName = name.replacingOccurrences(of: "\"", with: "'").replacingOccurrences(of: "\n", with: " ")
        let safeBody = body.replacingOccurrences(of: "</attached_file>", with: "<\\/attached_file>")
        let noteAttr = note.map { " note=\"\($0.replacingOccurrences(of: "\"", with: "'"))\"" } ?? ""
        return "<attached_file name=\"\(safeName)\"\(noteAttr)>\n\(safeBody)\n</attached_file>"
    }
}

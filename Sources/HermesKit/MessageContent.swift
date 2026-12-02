import Foundation

// MARK: - Media in messages

public enum MediaKind: String, Sendable, Hashable {
    case image, video, audio, document, file

    public static func from(path: String) -> MediaKind {
        let ext = (path as NSString).pathExtension.lowercased()
        if MessageContent.imageExtensions.contains(ext) { return .image }
        if MessageContent.videoExtensions.contains(ext) { return .video }
        if ["mp3", "m4a", "ogg", "oga", "opus", "wav", "flac", "aac"].contains(ext) { return .audio }
        if ["pdf", "md", "txt", "csv", "json", "doc", "docx", "xls", "xlsx", "ppt", "pptx", "html", "htm", "rtf"].contains(ext) { return .document }
        return .file
    }
}

/// Something a message shows besides its text.
public enum MediaRef: Hashable, Sendable, Identifiable {
    /// An image Cohort can load: `https://…`, `data:image/…` or a local cached file.
    case image(URL)
    /// A video file Cohort can stream (`https://…/clip.mp4`).
    case video(URL)
    case youtube(id: String)
    /// A file that lives on the Hermes host (`MEDIA:/home/…`, an uploaded attachment). A gateway hands it
    /// over; the API server has no file endpoint, so there it only shows if it was captured from a live reply.
    case serverFile(path: String, kind: MediaKind)
    /// A document sent from Cohort, inlined as text in an `<attached_file>` block.
    case attachedFile(name: String, kind: MediaKind)

    public var id: String {
        switch self {
        case .image(let u): "img:" + (u.scheme == "data" ? String(u.absoluteString.suffix(64)) : u.absoluteString)
        case .video(let u): "vid:" + u.absoluteString
        case .youtube(let id): "yt:" + id
        case .serverFile(let p, _): "file:" + p
        case .attachedFile(let name, _): "sent:" + name
        }
    }
}

/// A message's text with its media pulled out, ready to render.
public struct MessageContent: Equatable, Sendable {
    public var text: String
    public var media: [MediaRef]

    public init(text: String, media: [MediaRef]) {
        self.text = text
        self.media = media
    }

    static let imageExtensions: Set<String> = ["png", "jpg", "jpeg", "gif", "webp", "bmp", "heic", "avif", "tif", "tiff"]
    static let videoExtensions: Set<String> = ["mp4", "mov", "m4v", "webm", "mkv", "avi"]
    static let maxMedia = 12

    /// Pull images, videos and attachments out of `raw`:
    ///  - `MEDIA:<path>` tags (how the agent attaches files) and `![alt](<path or url>)` images are
    ///    removed from the text and shown as media.
    ///  - Uploaded attachments (`[Image attached at: <path>]`, `[The user sent a document: …]`) become chips.
    ///  - Bare image, video and YouTube links stay in the text and are also shown inline.
    public static func extract(_ raw: String) -> MessageContent {
        var text = raw
        var media: [MediaRef] = []
        func add(_ m: MediaRef) { if !media.contains(m) { media.append(m) } }

        // Documents Cohort inlined. First, so links and MEDIA tags inside them aren't picked up.
        text = replace(attachedFileRE, in: text) { g in
            add(.attachedFile(name: g[1], kind: MediaKind.from(path: g[1]) == .file ? .document : MediaKind.from(path: g[1])))
            return ""
        }

        // Files sent through a gateway, and what Hermes added to the message about them.
        let tail = matches(contextTailRE, in: text).first
        if let tail { text.removeLast(tail[0].count) }
        text = replace(fileRefRE, in: text) { g in
            let path = g[1].trimmingCharacters(in: CharacterSet(charactersIn: "`\"'"))
            let kind = MediaKind.from(path: path) == .file ? MediaKind.document : MediaKind.from(path: path)
            if path.hasPrefix("/") || path.dropFirst().hasPrefix(":") { add(.serverFile(path: path, kind: kind)) }
            // A path within the agent's folder says nothing about where that is.
            else if tail != nil { add(.attachedFile(name: (path as NSString).lastPathComponent, kind: kind)) }
            else { return g[0] }
            return ""
        }

        // Pictures a model without eyes was told about: what Hermes saw in each, before what you wrote.
        // Taken off whole, so nothing in a description is treated as part of your message.
        while let g = matches(imageNoteRE, in: text).first {
            let path = g[1].isEmpty ? g[2] : g[1]
            add(.serverFile(path: path, kind: MediaKind.from(path: path) == .file ? .image : MediaKind.from(path: path)))
            text.removeFirst(g[0].count)
        }

        // Uploaded attachments (gateway framing on user messages).
        text = replace(attachedRE, in: text) { g in
            add(.serverFile(path: g[1], kind: MediaKind.from(path: g[1]) == .file ? .image : MediaKind.from(path: g[1])))
            return ""
        }
        text = replace(imageRefRE, in: text) { g in
            let path = g[1].trimmingCharacters(in: CharacterSet(charactersIn: "`\"'"))
            guard path.hasPrefix("/") || path.dropFirst().hasPrefix(":") else { return g[0] }
            add(.serverFile(path: path, kind: MediaKind.from(path: path) == .file ? .image : MediaKind.from(path: path)))
            return ""
        }
        // What Hermes asks on your behalf when a picture came without words.
        if !media.isEmpty, text.trimmingCharacters(in: .whitespacesAndNewlines) == "What do you see in this image?" { text = "" }
        text = replace(sentFileRE, in: text) { g in
            let declared = g[1].lowercased(), path = g[3].isEmpty ? g[4] : g[3]
            let kind: MediaKind = declared.contains("image") || declared.contains("photo") ? .image
                : declared.contains("video") ? .video
                : declared.contains("audio") || declared.contains("voice") ? .audio
                : MediaKind.from(path: path) == .file ? .document : MediaKind.from(path: path)
            add(.serverFile(path: path, kind: kind))
            return ""
        }

        // Markdown images.
        text = replace(markdownImageRE, in: text) { g in
            let target = g[2]
            if let ref = ref(forImageTarget: target) { add(ref); return "" }
            return g[0]
        }

        // MEDIA:<path> tags.
        text = replace(mediaTagRE, in: text) { g in
            let path = [g[1], g[2], g[3], g[4]].first { !$0.isEmpty } ?? ""
            guard !path.isEmpty else { return g[0] }
            add(.serverFile(path: path, kind: MediaKind.from(path: path)))
            return ""
        }

        // Bare links: keep them in the text, show the media too.
        for g in matches(urlRE, in: text) {
            let s = g[0].trimmingCharacters(in: CharacterSet(charactersIn: ".,;:!?)]}'\"*_"))
            guard let url = URL(string: s), let host = url.host?.lowercased() else { continue }
            if let id = youTubeID(url: url, host: host) {
                add(.youtube(id: id))
                continue
            }
            let ext = url.pathExtension.lowercased()
            if imageExtensions.contains(ext) { add(.image(url)) }
            else if ["mp4", "mov", "m4v"].contains(ext) { add(.video(url)) }
        }

        text = text.replacingOccurrences(of: #"[ \t]+\n"#, with: "\n", options: .regularExpression)
            .replacingOccurrences(of: #"\n{3,}"#, with: "\n\n", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return .init(text: text, media: Array(media.prefix(maxMedia)))
    }

    /// One line for a sidebar: framing, media tags and attachments removed ("Photo" if that's all
    /// there was). Server previews are cut short, so half a `MEDIA:` path is dropped too.
    public static func preview(_ raw: String) -> String {
        let wrapper = MessageWrapper.parse(raw)
        if wrapper.body.firstMatch(of: /^\[The user (?:sent|attached) an image/) != nil, extract(wrapper.body).media.isEmpty { return "Photo" }
        let content = extract(wrapper.body)
        let text = content.text
            .replacingOccurrences(of: #"MEDIA:\S*"#, with: "", options: .regularExpression)
            .replacingOccurrences(of: #"(?:^|\s)@image:.*"#, with: "", options: .regularExpression)
            .replacingOccurrences(of: #"\[(?:Image|Photo|Video|File|Audio) attached at:[^\]]*\]?"#, with: "", options: .regularExpression)
            .replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespaces)
        var line = text
        if line.isEmpty, let first = content.media.first {
            switch first {
            case .image: line = "Photo"
            case .video: line = "Video"
            case .youtube: line = "YouTube video"
            case .attachedFile(let name, _): line = name
            case .serverFile(_, let kind):
                line = kind == .image ? "Photo" : kind == .video ? "Video" : kind == .audio ? "Audio" : "Attachment"
            }
        }
        if case .cronDelivery(let job) = wrapper.kind { return job + (line.isEmpty ? "" : ": " + line) }
        return line
    }

    /// `MEDIA:` paths in order of appearance (what the agent wrote while streaming).
    public static func mediaTagPaths(in text: String) -> [String] {
        matches(mediaTagRE, in: text).compactMap { g in [g[1], g[2], g[3], g[4]].first { !$0.isEmpty } }
    }

    /// The final reply from a live run has each image `MEDIA:` tag the server could read replaced by
    /// `![image](data:…)`; tags it couldn't read stay as they were. Returns one entry per tag, in
    /// order: the image bytes, or nil if the tag was left alone.
    public static func resolvedMedia(in finalText: String) -> [(data: Data?, mime: String?)] {
        var hits: [(Range<String.Index>, Data?, String?)] = []
        for g in matchRanges(markdownImageRE, in: finalText) where g.groups[2].hasPrefix("data:") {
            let (data, mime) = decodeDataURL(g.groups[2])
            hits.append((g.range, data, mime))
        }
        for g in matchRanges(mediaTagRE, in: finalText) { hits.append((g.range, nil, nil)) }
        return hits.sorted { $0.0.lowerBound < $1.0.lowerBound }.map { ($0.1, $0.2) }
    }

    public static func decodeDataURL(_ s: String) -> (Data?, String?) {
        guard s.hasPrefix("data:"), let comma = s.firstIndex(of: ",") else { return (nil, nil) }
        let header = s[s.index(s.startIndex, offsetBy: 5)..<comma]
        let mime = header.split(separator: ";").first.map(String.init)
        guard header.hasSuffix(";base64") else { return (nil, mime) }
        return (Data(base64Encoded: String(s[s.index(after: comma)...]), options: .ignoreUnknownCharacters), mime)
    }

    /// Replace each `![…](data:…)` in a live reply with the `MEDIA:` tag it stood for, so the text
    /// matches what the server stores.
    public static func restoringMediaTags(in finalText: String, paths: [String]) -> String {
        var i = 0
        return replace(markdownImageRE, in: finalText) { g in
            guard g[2].hasPrefix("data:") else { return g[0] }
            defer { i += 1 }
            return i < paths.count ? "MEDIA:" + paths[i] : g[0]
        }
    }

    static func ref(forImageTarget target: String) -> MediaRef? {
        let t = target.trimmingCharacters(in: CharacterSet(charactersIn: "<> "))
        if t.hasPrefix("data:image/"), let url = URL(string: t) { return .image(url) }
        if t.hasPrefix("http://") || t.hasPrefix("https://"), let url = URL(string: t) {
            return MediaKind.from(path: url.path) == .video ? .video(url) : .image(url)
        }
        if t.hasPrefix("/") || t.hasPrefix("~/") || t.hasPrefix("file://") {
            let path = t.hasPrefix("file://") ? (URL(string: t)?.path ?? t) : t
            let kind = MediaKind.from(path: path)
            return .serverFile(path: path, kind: kind == .file ? .image : kind)
        }
        return nil
    }

    static func youTubeID(url: URL, host: String) -> String? {
        let idRE = #"^[A-Za-z0-9_-]{11}$"#
        func valid(_ s: String?) -> String? { s.flatMap { $0.range(of: idRE, options: .regularExpression) != nil ? $0 : nil } }
        if host == "youtu.be" { return valid(url.pathComponents.dropFirst().first) }
        guard host == "youtube.com" || host.hasSuffix(".youtube.com") else { return nil }
        let parts = url.pathComponents.filter { $0 != "/" }
        if parts.first == "watch" {
            return valid(URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first { $0.name == "v" }?.value)
        }
        if let first = parts.first, ["shorts", "live", "embed"].contains(first) { return valid(parts.dropFirst().first) }
        return nil
    }

    // MARK: Patterns

    private static let pathExts = (imageExtensions.union(videoExtensions)
        .union(["mp3", "m4a", "ogg", "oga", "opus", "wav", "flac", "aac", "pdf", "md", "txt", "csv", "json", "zip", "html", "htm",
                "doc", "docx", "xls", "xlsx", "ppt", "pptx", "svg"])).sorted().joined(separator: "|")
    /// Mirrors Hermes' MEDIA_TAG_CLEANUP_RE: an optionally quoted or backticked absolute path.
    static let mediaTagRE = try! NSRegularExpression(
        pattern: #"[`"'*_]{0,3}MEDIA:\s*(?:`([^`\n]{1,1024})`|"([^"\n]{1,1024})"|'([^'\n]{1,1024})'|((?:~/|/)[^\s`"'*<>]{1,1024}?\.(?:"# + pathExts + #")))(?=[\s`"'*_,;:)\]}\[]|$)[`"'*_]{0,3}"#,
        options: [.caseInsensitive])
    /// No run of characters here takes in the one that starts the pattern over, and those in the two patterns around it
    /// have a longest length. Without that, a long line of `![` or of `MEDIA:/` is read to its end from each of them in
    /// turn, which for 100 KB took most of a minute with the window frozen, each time the chat was opened.
    /// (The address has no longest length: a picture can be written out whole in one.)
    static let markdownImageRE = try! NSRegularExpression(
        pattern: #"!\[([^\[\]\n]*)\]\(\s{0,100}(<[^<>\n]+>|(?:[^()\s]++|\([^()\s]*+\))+)(?:\s{1,100}"[^"\n]{0,1000}")?\s{0,100}\)"#)
    static let attachedRE = try! NSRegularExpression(
        pattern: #"\[(?:Image|Photo|Video|File|Audio) attached at: ([^\]\n]{1,1024}+)\](?:\n\[[^\]\n]{1,40}\])?"#, options: [.caseInsensitive])
    static let imageNoteRE = try! NSRegularExpression(
        pattern: #"\A\s*\[The user (?:(?:sent|attached) an image(?! but)[\s\S]*?\]\n\[If you need a closer look, use vision_analyze with image_url: ([^\n]+?)(?: ~)?\]|sent an image but [^\n]*? image_url: ([^\n]+?)\])(?:\s+|\z)"#)
    static let imageRefRE = try! NSRegularExpression(
        pattern: #"(?m)^@image:(`[^`\n]+`|"[^"\n]+"|'[^'\n]+'|\S+)$(?:\n\[screenshot\]$)*"#)
    static let sentFileRE = try! NSRegularExpression(
        pattern: #"\[The user sent an? ([^:\]\n]{1,40}): '([^'\n]+)'\. It is saved at: (?:([^\]\n]+?)\. Its [^\]]*|(\S+?)\.?(?:\s[^\]]*)?)\]"#)
    /// A file of its own line, as Cohort and Hermes' desktop app send them.
    static let fileRefRE = try! NSRegularExpression(pattern: #"(?m)^@file:(`[^`\n]+`|"[^"\n]+"|'[^'\n]+'|\S+)$"#)
    /// What Hermes adds to the end of a message with references in it.
    static let contextTailRE = try! NSRegularExpression(
        pattern: #"(?:\n\n--- Context Warnings ---\n- @[\s\S]*|\n\n--- Attached Context ---\n\n(?:📎|📄|📁|🌐|🧾|📌) @[\s\S]*)\z"#)
    static let urlRE = try! NSRegularExpression(pattern: #"https?://[^\s<>()\[\]"'`]+"#)
    /// `OutgoingMessage.attachedFileBlock`. A block Hermes cut short (64 KiB cap) runs to the end.
    static let attachedFileRE = try! NSRegularExpression(
        pattern: #"<attached_file name="([^"\n]*)"[^>\n]*>[\s\S]*?(?:</attached_file>|\z)"#)

    // MARK: Regex helpers

    static func matches(_ re: NSRegularExpression, in s: String) -> [[String]] {
        matchRanges(re, in: s).map(\.groups)
    }

    static func matchRanges(_ re: NSRegularExpression, in s: String) -> [(range: Range<String.Index>, groups: [String])] {
        re.matches(in: s, range: NSRange(s.startIndex..., in: s)).compactMap { m in
            guard let r = Range(m.range, in: s) else { return nil }
            let groups = (0..<m.numberOfRanges).map { i -> String in
                Range(m.range(at: i), in: s).map { String(s[$0]) } ?? ""
            }
            return (r, groups)
        }
    }

    static func replace(_ re: NSRegularExpression, in s: String, with transform: ([String]) -> String) -> String {
        var out = ""
        var cursor = s.startIndex
        for m in matchRanges(re, in: s) {
            out += s[cursor..<m.range.lowerBound]
            out += transform(m.groups)
            cursor = m.range.upperBound
        }
        out += s[cursor...]
        return out
    }
}

// MARK: - Gateway framing

public enum GatewayFraming {
    /// Compacting a chat can put the summary of what it removed into a message it keeps. That message alone.
    public static func withoutSummary(_ text: String) -> String {
        let prior = "[PRIOR CONTEXT — for reference only; not a new message]"
        if text.hasPrefix(prior), let end = text.range(of: "[END OF PRIOR CONTEXT — COMPACTION SUMMARY BELOW]") {
            return text[..<end.lowerBound].dropFirst(prior.count).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        if text.hasPrefix("[CONTEXT COMPACTION"), let end = text.range(of: "--- END OF CONTEXT SUMMARY"),
           let close = text[end.upperBound...].range(of: " ---") {
            return text[close.upperBound...].trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return text
    }

    /// Strip the machine framing Hermes' chat gateways wrap around what you actually typed:
    /// `[Triggering message id: …]` lines and `[OUT-OF-BAND USER MESSAGE …]` (a "steer" sent
    /// while the agent was busy).
    public static func strip(_ text: String) -> String {
        var t = withoutSummary(text)
        t = t.replacingOccurrences(of: #"(?m)^\[Triggering message id: [^\n]*\]\n*"#, with: "", options: .regularExpression)
        if t.hasPrefix("[OUT-OF-BAND USER MESSAGE") {
            var lines = t.components(separatedBy: "\n")
            lines.removeFirst()
            lines.removeAll { line in
                line.hasPrefix("[/OUT-OF-BAND USER MESSAGE")
                    || line.hasPrefix("Gateway message origin")
                    || line.hasPrefix("Do not guess a reply destination")
                    || (line.hasPrefix("{\"") && line.hasSuffix("}"))
            }
            t = lines.joined(separator: "\n")
        }
        return t.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

// MARK: - Timeline events

/// Rows the transcript shows as a small centred line rather than a bubble, matching Hermes' own TUI.
public enum TimelineEvent: Equatable, Sendable {
    case modelChanged
    case resumed
    case personalityChanged
    case background(String)
    case failedTurn(String)

    public var text: String {
        switch self {
        case .modelChanged: "Model changed"
        case .resumed: "Resumed an interrupted turn"
        case .personalityChanged: "Personality changed"
        case .background(let s), .failedTurn(let s): s
        }
    }

    public var isWarning: Bool { if case .failedTurn = self { true } else { false } }
}

extension HermesMessage {
    /// Hermes marks machinery turns with `display_kind`. Note the API server also stamps ordinary
    /// messages you send through it as `internal_notification`, so that kind alone means nothing:
    /// only text that *looks* like a notice ("[IMPORTANT: Background process …]") is treated as one.
    public var timelineEvent: TimelineEvent? {
        switch display_kind {
        case "model_switch": return .modelChanged
        case "auto_continue": return .resumed
        case "personality_switch": return .personalityChanged
        case "process_complete", "async_delegation_complete":
            return .background(displayText ?? Self.noticeSummary(text) ?? "Background work finished")
        case "failed_turn":
            return .failedTurn(text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "This turn didn’t finish." : text)
        case "internal_notification":
            return Self.isMachineryNotice(text, hasLabel: displayText != nil) ? .background(displayText ?? Self.noticeSummary(text) ?? "Background update") : nil
        default:
            return nil
        }
    }

    /// A bare "[tag] " opening is only a notice when Hermes labelled the row: people type
    /// "[todo] buy milk" too, and the API server stamps their messages with the same kind.
    static func isMachineryNotice(_ text: String, hasLabel: Bool) -> Bool {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return t.hasPrefix("[IMPORTANT:") || t.hasPrefix("[ASYNC DELEGATION") || t.hasPrefix("[SYSTEM") || t.hasPrefix("[System:")
            || (hasLabel && t.range(of: #"^\[[a-z][a-z0-9_-]{1,30}\] "#, options: .regularExpression) != nil)
    }

    static func noticeSummary(_ text: String) -> String? {
        let lower = text.lowercased()
        if lower.contains("async delegation") || lower.contains("subagent") {
            if let n = text.range(of: #"(\d+) subagents?"#, options: .regularExpression) {
                return "Background agents finished (\(text[n].split(separator: " ")[0]))"
            }
            return "Background agent finished"
        }
        if let r = text.range(of: #"(\d+) background process"#, options: .regularExpression) {
            return "\(text[r].split(separator: " ")[0]) background processes finished"
        }
        if lower.contains("background process") { return "Background process finished" }
        if let r = text.range(of: #"^\[([a-z][a-z0-9_-]{1,30})\] ([^\n]{1,80})"#, options: .regularExpression) {
            return String(text[r]).replacingOccurrences(of: #"^\[([^\]]+)\] "#, with: "$1: ", options: .regularExpression)
        }
        return nil
    }
}

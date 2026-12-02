import Foundation

// All models decode leniently: every field is optional because older Hermes builds omit
// fields that newer ones add. Nothing here should ever fail to decode just because a key
// is missing or has a slightly different type.

/// Arbitrary JSON, used where the server's shape varies between versions.
public enum JSONValue: Codable, Sendable, Hashable {
    case string(String), number(Double), bool(Bool), object([String: JSONValue]), array([JSONValue]), null

    public init(from decoder: Decoder) throws {
        let c = try decoder.singleValueContainer()
        if c.decodeNil() { self = .null }
        else if let b = try? c.decode(Bool.self) { self = .bool(b) }
        else if let n = try? c.decode(Double.self) { self = .number(n) }
        else if let s = try? c.decode(String.self) { self = .string(s) }
        else if let a = try? c.decode([JSONValue].self) { self = .array(a) }
        else { self = .object(try c.decode([String: JSONValue].self)) }
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.singleValueContainer()
        switch self {
        case .string(let s): try c.encode(s)
        case .number(let n): try c.encode(n)
        case .bool(let b): try c.encode(b)
        case .object(let o): try c.encode(o)
        case .array(let a): try c.encode(a)
        case .null: try c.encodeNil()
        }
    }

    public var boolValue: Bool? { if case .bool(let b) = self { b } else { nil } }
    public var stringValue: String? { if case .string(let s) = self { s } else { nil } }
    public var isTruthy: Bool {
        switch self {
        case .bool(let b): b
        case .number(let n): n != 0
        case .string(let s): !s.isEmpty
        case .object, .array: true
        case .null: false
        }
    }
}

/// A timestamp the server may send as epoch seconds (number or numeric string) or ISO-8601.
public struct FlexibleDate: Codable, Sendable, Hashable {
    public let date: Date

    public init(_ date: Date) { self.date = date }

    public init(from decoder: Decoder) throws {
        let c = try decoder.singleValueContainer()
        if let n = try? c.decode(Double.self) {
            guard let d = Self.fromEpoch(n) else { throw DecodingError.dataCorruptedError(in: c, debugDescription: "Not a date: \(n)") }
            date = d
        } else if let s = try? c.decode(String.self) {
            if let n = Double(s) {
                guard let d = Self.fromEpoch(n) else { throw DecodingError.dataCorruptedError(in: c, debugDescription: "Not a date: \(s)") }
                date = d
            } else if let d = Self.parseISO(s) {
                date = d
            } else {
                throw DecodingError.dataCorruptedError(in: c, debugDescription: "Unrecognized date: \(s)")
            }
        } else {
            throw DecodingError.dataCorruptedError(in: c, debugDescription: "Expected a date")
        }
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.singleValueContainer()
        try c.encode(date.timeIntervalSince1970)
    }

    private static func fromEpoch(_ n: Double) -> Date? {
        // Milliseconds sneak in from some JS-side writers.
        let seconds = n > 100_000_000_000 ? n / 1000 : n
        // "nan", "inf" and 1e300 read as numbers too, and nothing that shows a date expects them.
        guard seconds.isFinite, abs(seconds) < 100_000_000_000 else { return nil }
        return Date(timeIntervalSince1970: seconds)
    }

    private static func parseISO(_ s: String) -> Date? {
        let withFraction = ISO8601DateFormatter()
        withFraction.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let d = withFraction.date(from: s) { return d }
        let plain = ISO8601DateFormatter()
        plain.formatOptions = [.withInternetDateTime]
        if let d = plain.date(from: s) { return d }
        // Python's isoformat() without a zone: treat as UTC.
        let naive = DateFormatter()
        naive.locale = Locale(identifier: "en_US_POSIX")
        naive.timeZone = TimeZone(identifier: "UTC")
        for format in ["yyyy-MM-dd'T'HH:mm:ss.SSSSSS", "yyyy-MM-dd'T'HH:mm:ss", "yyyy-MM-dd HH:mm:ss"] {
            naive.dateFormat = format
            if let d = naive.date(from: s) { return d }
        }
        return nil
    }
}

// MARK: - Health / capabilities

public struct HermesHealth: Decodable, Sendable {
    public var status: String?
    public var platform: String?
    public var version: String?
}

public struct HermesCapabilities: Decodable, Sendable {
    public struct Auth: Decodable, Sendable { public var type: String?; public var required: Bool? }
    public struct Endpoint: Decodable, Sendable { public var method: String?; public var path: String? }

    public var object: String?
    public var platform: String?
    public var model: String?
    public var auth: Auth?
    public var features: [String: JSONValue]?
    public var endpoints: [String: Endpoint]?

    public func supports(_ feature: String) -> Bool { features?[feature]?.isTruthy ?? false }
}

public struct HermesModelList: Decodable, Sendable {
    public struct Model: Decodable, Sendable { public var id: String; public var owned_by: String?; public var parent: String? }
    public var data: [Model]
}

// MARK: - Sessions

public struct HermesSession: Codable, Sendable, Hashable, Identifiable {
    public var id: String
    public var source: String?
    public var title: String?
    public var model: String?
    public var started_at: FlexibleDate?
    public var ended_at: FlexibleDate?
    public var last_active: FlexibleDate?
    public var end_reason: String?
    public var message_count: Int?
    public var tool_call_count: Int?
    public var parent_session_id: String?
    public var preview: String?
    public var pinned: Bool?
    public var archived: Bool?
    public var hidden: Bool?
    /// 0.23+: delegate/tool child sessions.
    public var is_internal_child: Bool?
    public var input_tokens: Int?
    public var output_tokens: Int?
    public var cache_read_tokens: Int?
    public var cache_write_tokens: Int?
    public var reasoning_tokens: Int?
    public var estimated_cost_usd: Double?
    public var actual_cost_usd: Double?

    enum CodingKeys: String, CodingKey {
        case id, source, title, model, started_at, ended_at, last_active, end_reason, message_count,
             tool_call_count, parent_session_id, preview, pinned, archived, hidden, is_internal_child,
             input_tokens, output_tokens, cache_read_tokens, cache_write_tokens, reasoning_tokens,
             estimated_cost_usd, actual_cost_usd
    }

    public init(id: String, source: String? = nil, title: String? = nil, model: String? = nil,
                started_at: Date? = nil, last_active: Date? = nil, end_reason: String? = nil,
                message_count: Int? = nil, preview: String? = nil, parent_session_id: String? = nil, is_internal_child: Bool? = nil) {
        self.id = id
        self.source = source
        self.title = title
        self.model = model
        self.started_at = started_at.map(FlexibleDate.init)
        self.last_active = last_active.map(FlexibleDate.init)
        self.end_reason = end_reason
        self.message_count = message_count
        self.preview = preview
        self.parent_session_id = parent_session_id
        self.is_internal_child = is_internal_child
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        source = try? c.decodeIfPresent(String.self, forKey: .source)
        title = try? c.decodeIfPresent(String.self, forKey: .title)
        model = try? c.decodeIfPresent(String.self, forKey: .model)
        started_at = try? c.decodeIfPresent(FlexibleDate.self, forKey: .started_at)
        ended_at = try? c.decodeIfPresent(FlexibleDate.self, forKey: .ended_at)
        last_active = try? c.decodeIfPresent(FlexibleDate.self, forKey: .last_active)
        end_reason = try? c.decodeIfPresent(String.self, forKey: .end_reason)
        message_count = try? c.decodeIfPresent(Int.self, forKey: .message_count)
        tool_call_count = try? c.decodeIfPresent(Int.self, forKey: .tool_call_count)
        parent_session_id = try? c.decodeIfPresent(String.self, forKey: .parent_session_id)
        preview = try? c.decodeIfPresent(String.self, forKey: .preview)
        pinned = Self.flag(c, .pinned)
        archived = Self.flag(c, .archived)
        hidden = Self.flag(c, .hidden)
        is_internal_child = Self.flag(c, .is_internal_child)
        input_tokens = try? c.decodeIfPresent(Int.self, forKey: .input_tokens)
        output_tokens = try? c.decodeIfPresent(Int.self, forKey: .output_tokens)
        cache_read_tokens = try? c.decodeIfPresent(Int.self, forKey: .cache_read_tokens)
        cache_write_tokens = try? c.decodeIfPresent(Int.self, forKey: .cache_write_tokens)
        reasoning_tokens = try? c.decodeIfPresent(Int.self, forKey: .reasoning_tokens)
        estimated_cost_usd = try? c.decodeIfPresent(Double.self, forKey: .estimated_cost_usd)
        actual_cost_usd = try? c.decodeIfPresent(Double.self, forKey: .actual_cost_usd)
    }

    /// What the provider billed, or Hermes' estimate when it isn't known.
    public var cost: (usd: Double, isEstimate: Bool)? {
        if let actual_cost_usd, actual_cost_usd > 0 { return (actual_cost_usd, false) }
        return estimated_cost_usd.map { ($0, true) }
    }

    /// SQLite-backed builds sometimes send 0/1 instead of booleans.
    private static func flag(_ c: KeyedDecodingContainer<CodingKeys>, _ key: CodingKeys) -> Bool? {
        if let b = try? c.decodeIfPresent(Bool.self, forKey: key) { return b }
        if let i = try? c.decodeIfPresent(Int.self, forKey: key) { return i != 0 }
        return nil
    }

    /// Most recent activity, falling back through the timestamps older servers provide.
    public var activityDate: Date? { (last_active ?? ended_at ?? started_at)?.date }
}

public struct HermesSessionList: Decodable, Sendable {
    public var data: [HermesSession]
    public var has_more: Bool?
}

// MARK: - Messages

public struct HermesToolCall: Decodable, Sendable, Hashable {
    public struct Function: Decodable, Sendable, Hashable { public var name: String?; public var arguments: String? }
    public var id: String?
    public var function: Function?
}

public struct HermesMessage: Decodable, Sendable, Hashable, Identifiable {
    public var rawID: JSONValue?
    public var session_id: String?
    public var role: String
    public var text: String
    public var imageCount: Int
    /// Loadable image parts (`https://…` or `data:image/…`) from OpenAI-style content arrays.
    public var imageURLs: [String] = []
    public var tool_name: String?
    public var tool_calls: [HermesToolCall]?
    public var tool_call_id: String?
    public var timestamp: FlexibleDate?
    public var display_kind: String?
    /// `display_metadata.display_text`: Hermes' own short label for timeline rows.
    public var displayText: String?
    /// The reply stops where Hermes was interrupted; this is all of it there is.
    public var wasCutOff = false
    public var reasoning: String?

    public var id: String {
        switch rawID {
        // Not `Int(n)`: that ends the app on a number too large for one.
        case .number(let n): Int(exactly: n.rounded(.towardZero)).map { String($0) } ?? String(n)
        case .string(let s): s
        default: "\(role)-\(timestamp?.date.timeIntervalSince1970 ?? 0)-\(text.hashValue)"
        }
    }

    enum CodingKeys: String, CodingKey {
        case id, session_id, role, content, tool_name, tool_calls, tool_call_id, timestamp, display_kind, display_metadata, reasoning
    }

    public init(role: String, text: String, timestamp: Date? = nil, id: String? = nil, displayKind: String? = nil) {
        self.rawID = id.map(JSONValue.string)
        self.display_kind = displayKind
        self.role = role
        self.text = text
        self.imageCount = 0
        self.timestamp = timestamp.map(FlexibleDate.init)
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        rawID = try? c.decodeIfPresent(JSONValue.self, forKey: .id)
        session_id = try? c.decodeIfPresent(String.self, forKey: .session_id)
        role = (try? c.decodeIfPresent(String.self, forKey: .role)) ?? "assistant"
        tool_name = try? c.decodeIfPresent(String.self, forKey: .tool_name)
        tool_calls = try? c.decodeIfPresent([HermesToolCall].self, forKey: .tool_calls)
        tool_call_id = try? c.decodeIfPresent(String.self, forKey: .tool_call_id)
        timestamp = try? c.decodeIfPresent(FlexibleDate.self, forKey: .timestamp)
        display_kind = try? c.decodeIfPresent(String.self, forKey: .display_kind)
        var metadata = (try? c.decodeIfPresent(JSONValue.self, forKey: .display_metadata)) ?? nil
        if case .string(let s)? = metadata { metadata = try? JSONDecoder().decode(JSONValue.self, from: Data(s.utf8)) }
        if case .object(let meta)? = metadata {
            wasCutOff = meta["interrupted"] == .bool(true)
            displayText = meta["display_text"]?.stringValue
        }
        reasoning = try? c.decodeIfPresent(String.self, forKey: .reasoning)
        // Content is either a string or an OpenAI-style array of parts.
        let content = try? c.decodeIfPresent(JSONValue.self, forKey: .content)
        (text, imageCount, imageURLs) = Self.flatten(content)
    }

    static func flatten(_ content: JSONValue?) -> (String, Int, [String]) {
        switch content {
        case .string(let s): return (s, 0, [])
        case .array(let parts):
            var texts: [String] = []
            var images = 0
            var urls: [String] = []
            for part in parts {
                guard case .object(let o) = part else { continue }
                let type = o["type"]?.stringValue ?? ""
                if type.contains("image") {
                    images += 1
                    var url = o["image_url"]?.stringValue
                    if url == nil, case .object(let ref)? = o["image_url"] { url = ref["url"]?.stringValue }
                    if let url, url.hasPrefix("https://") || url.hasPrefix("http://") || url.hasPrefix("data:image/") { urls.append(url) }
                }
                if let t = o["text"]?.stringValue { texts.append(t) }
            }
            return (texts.joined(separator: "\n"), images, urls)
        default: return ("", 0, [])
        }
    }

    /// True for rows a chat transcript should show as a bubble. (`timelineEvent` rows show as a
    /// centred line instead; `hidden` rows not at all.)
    public var isConversational: Bool {
        guard display_kind != "hidden", timelineEvent == nil else { return false }
        guard role == "user" || role == "assistant" else { return false }
        return !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || imageCount > 0
    }
}

public struct HermesMessageList: Decodable, Sendable {
    public var data: [HermesMessage]
}

// MARK: - Jobs (cron)

public struct HermesJob: Decodable, Sendable, Hashable, Identifiable {
    public var id: String
    public var name: String?
    public var prompt: String?
    public var enabled: Bool?
    public var state: String?
    public var scheduleDisplay: String?
    /// The schedule as Hermes parses it ("0 8 * * *"), for editing.
    public var scheduleExpression: String?
    public var next_run_at: FlexibleDate?
    public var last_run_at: FlexibleDate?
    public var last_status: String?
    public var last_error: String?
    public var created_at: FlexibleDate?
    /// "origin", "local", "discord", "telegram:<chat>", …
    public var deliver: String?
    public var originPlatform: String?
    public var originChatName: String?
    public var runCount: Int?
    public var lastDeliveryOutcome: String?
    public var skills: [String] = []

    enum CodingKeys: String, CodingKey {
        case id, job_id, name, prompt, enabled, state, schedule, schedule_display, next_run_at, last_run_at, last_status, paused
        case last_error, created_at, deliver, origin, `repeat`, latest_execution, skills
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = (try? c.decodeIfPresent(String.self, forKey: .id))
            ?? (try? c.decodeIfPresent(String.self, forKey: .job_id)) ?? UUID().uuidString
        name = try? c.decodeIfPresent(String.self, forKey: .name)
        prompt = try? c.decodeIfPresent(String.self, forKey: .prompt)
        enabled = try? c.decodeIfPresent(Bool.self, forKey: .enabled)
        if enabled == nil, let paused = try? c.decodeIfPresent(Bool.self, forKey: .paused) { enabled = !paused }
        state = try? c.decodeIfPresent(String.self, forKey: .state)
        next_run_at = try? c.decodeIfPresent(FlexibleDate.self, forKey: .next_run_at)
        last_run_at = try? c.decodeIfPresent(FlexibleDate.self, forKey: .last_run_at)
        last_status = try? c.decodeIfPresent(String.self, forKey: .last_status)
        last_error = try? c.decodeIfPresent(String.self, forKey: .last_error)
        created_at = try? c.decodeIfPresent(FlexibleDate.self, forKey: .created_at)
        deliver = try? c.decodeIfPresent(String.self, forKey: .deliver)
        skills = (try? c.decodeIfPresent([String].self, forKey: .skills)) ?? []
        if case .object(let o)? = try? c.decodeIfPresent(JSONValue.self, forKey: .origin) {
            originPlatform = o["platform"]?.stringValue
            originChatName = o["chat_name"]?.stringValue
        }
        if case .object(let o)? = try? c.decodeIfPresent(JSONValue.self, forKey: .repeat), let n = o["completed"]?.intValue {
            runCount = n
        }
        if case .object(let o)? = try? c.decodeIfPresent(JSONValue.self, forKey: .latest_execution) {
            lastDeliveryOutcome = o["delivery_outcome"]?.stringValue
        }
        if case .object(let o)? = try? c.decodeIfPresent(JSONValue.self, forKey: .schedule) {
            scheduleExpression = o["expr"]?.stringValue ?? o["run_at"]?.stringValue
        }
        // "schedule" is a dict on current builds ({kind, expr, display}) and a string on old ones.
        if let s = try? c.decodeIfPresent(String.self, forKey: .schedule_display) {
            scheduleDisplay = s
        } else if let sched = try? c.decodeIfPresent(JSONValue.self, forKey: .schedule) {
            switch sched {
            case .string(let s): scheduleDisplay = s
            case .object(let o): scheduleDisplay = o["display"]?.stringValue ?? o["expr"]?.stringValue ?? o["kind"]?.stringValue
            default: scheduleDisplay = nil
            }
        }
    }

    public var displayName: String {
        if let name, !name.isEmpty { return name }
        if let prompt, !prompt.isEmpty { return String(prompt.prefix(40)) }
        return id
    }

    public var isPaused: Bool { enabled == false || state == "paused" }

    /// The schedule in words. Hermes already phrases intervals ("every 10m"), but cron-style
    /// schedules come back as raw expressions ("0 8,12,16,20 * * *").
    public var friendlySchedule: String? {
        guard let s = scheduleDisplay else { return nil }
        return CronDescriber.describe(s) ?? s
    }
    public var lastRunFailed: Bool { ["error", "failed", "failure"].contains(last_status?.lowercased() ?? "") }

    /// Where results go, in words: "Discord (j4ckxyz)", "Saved on the server", …
    public var deliveryDescription: String? {
        let target = (deliver ?? "").lowercased()
        func pretty(_ p: String) -> String { p.prefix(1).uppercased() + p.dropFirst() }
        switch target {
        case "", "none": return nil
        case "local": return String(localized: "Saved on the server")
        case "origin":
            guard let p = originPlatform else { return String(localized: "Where it was created") }
            return originChatName.map { "\(pretty(p)) (\($0))" } ?? pretty(p)
        default:
            return pretty(String(target.split(separator: ":").first ?? Substring(target)))
        }
    }
}

// MARK: - Message wrappers

/// Hermes wraps some user-role messages in machine framing that a transcript should present
/// differently (both formats come from the gateway source):
///  - `[Cron delivery: <job name>]\n<text>` — a routine's result mirrored into the chat. The agent
///    sent it to *you*, so it belongs on the agent's side of the conversation.
///  - `[Replying to …: "<quoted>"]\n<text>` — the user replied to an earlier message on Discord/Telegram.
public struct MessageWrapper: Equatable, Sendable {
    public enum Kind: Equatable, Sendable {
        case plain
        case cronDelivery(job: String)
        case reply(quote: String, routine: String?)
    }
    public var kind: Kind
    public var body: String

    public init(kind: Kind, body: String) {
        self.kind = kind
        self.body = body
    }

    public static func parse(_ raw: String) -> MessageWrapper {
        let text = GatewayFraming.strip(raw)
        if let typed = SkillMessage.typed(text) { return .init(kind: .plain, body: typed) }
        let cronPrefix = "[Cron delivery: "
        if text.hasPrefix(cronPrefix) {
            let afterPrefix = text.index(text.startIndex, offsetBy: cronPrefix.count)
            // Stored messages put the text on its own line. A sidebar preview is flattened to one line,
            // where the last "]" may belong to the text, so take the first one followed by a space.
            guard let close = text.range(of: "]\n") ?? text.range(of: "] ") ?? text.range(of: "]", options: .backwards) else {
                // A truncated preview ("[Cron delivery: Daily Surf…") — the name is all there is.
                return .init(kind: .cronDelivery(job: String(text[afterPrefix...]).trimmingCharacters(in: CharacterSet(charactersIn: "… ."))), body: "")
            }
            let name = String(text[afterPrefix..<close.lowerBound])
            return .init(kind: .cronDelivery(job: name), body: String(text[close.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines))
        }
        if text.hasPrefix("[Replying to") {
            let isCron = text.hasPrefix("[Replying to an earlier scheduled cron delivery")
            let opener = isCron ? text.range(of: "): \"") : text.range(of: ": \"")
            if let opener {
                let rest = text[opener.upperBound...]
                let close = rest.range(of: "\"]\n") ?? (rest.hasSuffix("\"]") ? rest.range(of: "\"]", options: .backwards) : nil)
                if let close {
                    var quote = String(rest[..<close.lowerBound])
                    var routine: String?
                    // Cron quotes look like "Cronjob Response: <name>\n(job_id: …)\n-----\n\n<body>\n\nTo stop or manage…"
                    if isCron || quote.hasPrefix("Cronjob Response: ") || quote.hasPrefix("[Cron delivery: ") {
                        let lines = quote.components(separatedBy: "\n")
                        if let first = lines.first {
                            for p in ["Cronjob Response: ", "[Cron delivery: "] where first.hasPrefix(p) {
                                routine = String(first.dropFirst(p.count)).trimmingCharacters(in: CharacterSet(charactersIn: "] "))
                            }
                        }
                        let bodyLines = lines.drop { !$0.hasPrefix("---") }.dropFirst()
                        if !bodyLines.isEmpty { quote = bodyLines.joined(separator: "\n") }
                        if let r = quote.range(of: "\n\nTo stop or manage this job") { quote = String(quote[..<r.lowerBound]) }
                    }
                    let body = String(rest[close.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines)
                    return .init(kind: .reply(quote: quote.trimmingCharacters(in: .whitespacesAndNewlines), routine: routine), body: body)
                }
            }
        }
        return .init(kind: .plain, body: text)
    }
}

public struct HermesJobList: Decodable, Sendable {
    public var jobs: [HermesJob]

    enum CodingKeys: String, CodingKey { case jobs, data }

    public init(from decoder: Decoder) throws {
        // Older builds return {"jobs": [...]}, newer list endpoints {"data": [...]}, some a bare array.
        if let c = try? decoder.container(keyedBy: CodingKeys.self) {
            jobs = (try? c.decode([HermesJob].self, forKey: .jobs))
                ?? (try? c.decode([HermesJob].self, forKey: .data)) ?? []
        } else {
            jobs = (try? decoder.singleValueContainer().decode([HermesJob].self)) ?? []
        }
    }
}

// MARK: - Cron in words

public enum CronDescriber {
    /// Common 5-field cron patterns in plain English; nil when the input isn't one we can phrase.
    public static func describe(_ expr: String, locale: Locale = .current) -> String? {
        let f = expr.split(separator: " ").map(String.init)
        guard f.count == 5 else { return nil }
        let (min, hour, dom, mon, dow) = (f[0], f[1], f[2], f[3], f[4])
        guard dom == "*", mon == "*" else { return nil }

        if min.hasPrefix("*/"), hour == "*", dow == "*", let n = Int(min.dropFirst(2)) {
            return n == 1 ? "every minute" : "every \(n) minutes"
        }
        if let m = Int(min), hour.hasPrefix("*/"), let n = Int(hour.dropFirst(2)), dow == "*" {
            return (n == 1 ? "every hour" : "every \(n) hours") + (m == 0 ? "" : " at :\(String(format: "%02d", m))")
        }
        if let m = Int(min), hour == "*", dow == "*" {
            return "every hour at :\(String(format: "%02d", m))"
        }
        guard let m = Int(min), (0...59).contains(m) else { return nil }
        let hours = hour.split(separator: ",").compactMap { Int($0) }
        guard !hours.isEmpty, hours.count == hour.split(separator: ",").count, hours.allSatisfy({ (0...23).contains($0) }) else { return nil }
        let times = hours.map { time($0, m, locale) }
        let at = times.count == 1 ? times[0] : times.dropLast().joined(separator: ", ") + " and " + times.last!

        switch dow {
        case "*": return "every day at \(at)"
        case "1-5", "MON-FRI", "mon-fri": return "weekdays at \(at)"
        case "0,6", "6,0", "SAT,SUN", "sat,sun": return "weekends at \(at)"
        default:
            let days = dow.split(separator: ",").compactMap { Int($0) }
            guard !days.isEmpty, days.count == dow.split(separator: ",").count else { return nil }
            var calendar = Calendar(identifier: .gregorian)
            calendar.locale = locale
            let names = calendar.weekdaySymbols
            let list = days.compactMap { (0...7).contains($0) ? names[$0 % 7] + "s" : nil }
            guard !list.isEmpty else { return nil }
            return (list.count == 1 ? list[0] : list.dropLast().joined(separator: ", ") + " and " + list.last!) + " at \(at)"
        }
    }

    private static func time(_ h: Int, _ m: Int, _ locale: Locale) -> String {
        var c = DateComponents(); c.hour = h; c.minute = m
        let date = Calendar(identifier: .gregorian).date(from: c) ?? .now
        let style = Date.FormatStyle(date: .omitted, time: .shortened).locale(locale)
        return date.formatted(style)
    }
}

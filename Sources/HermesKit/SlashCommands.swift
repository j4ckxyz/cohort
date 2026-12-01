import Foundation

/// Something you can run by typing `/name`.
public struct SlashCommand: Identifiable, Hashable, Sendable {
    /// `.app` is Cohort's own; the rest come from the server.
    public enum Kind: Hashable, Sendable { case app, command, skill }

    public var name: String
    public var detail: String
    /// What goes after the name: "<question>", "[on|off]".
    public var hint: String?
    /// The words that can go there, when there's a fixed set.
    public var options: [String]
    public var kind: Kind
    public var aliases: [String]
    /// How often it's been used, for the order skills are listed in.
    public var usage: Int
    /// It came with Hermes rather than being added by you.
    public var bundled: Bool

    public init(name: String, detail: String, hint: String? = nil, options: [String] = [], kind: Kind = .command,
                aliases: [String] = [], usage: Int = 0, bundled: Bool = false) {
        self.name = name
        self.detail = detail
        self.hint = hint
        self.options = options
        self.kind = kind
        self.aliases = aliases
        self.usage = usage
        self.bundled = bundled
    }

    public var id: String { name }
    /// Hermes' own, but made for its terminal or for messaging apps.
    public static func isForOtherApps(_ name: String) -> Bool { SlashCatalog.notHere.contains(name) }
    /// A message that is a skill's whole text (and what was asked of it).
    public static func isSkillMessage(_ text: String) -> Bool { SkillMessage.typed(text) != nil }
    /// It does nothing on its own: "<question>", but not "[question]".
    public var needsArgument: Bool { hint?.hasPrefix("<") == true }
    public var takesArgument: Bool { hint != nil || !options.isEmpty || kind == .skill }
}

/// A typed line that is a command: a slash, a bare name, then nothing or a space. `/usr/local` isn't one.
public struct SlashLine: Equatable, Sendable {
    /// Lower-cased: Hermes doesn't tell cases apart.
    public var name: String
    /// What follows, exactly as typed.
    public var argument: String
    public var text: String { argument.isEmpty ? "/" + name : "/" + name + " " + argument }

    public init?(_ raw: String) {
        let line = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard line.first == "/" else { return nil }
        let rest = line.dropFirst()
        let end = rest.firstIndex(where: \.isWhitespace) ?? rest.endIndex
        let name = rest[..<end]
        guard !name.isEmpty, !name.contains("/") else { return nil }
        self.name = name.lowercased()
        argument = rest[end...].trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

/// What came of a command.
public enum SlashOutcome: Equatable, Sendable {
    /// Text to show. Nothing was added to the chat.
    case output(String)
    /// Send `text` as your next message, shown as `display`.
    case message(text: String, display: String?, notice: String?)
    /// Put `text` in the message field for you to finish.
    case prefill(String, notice: String?)
}

/// What a gateway says it can run (`commands.catalog`).
enum SlashCatalog {
    /// Hermes' terminal and messaging commands: they move things Cohort doesn't have, or has its own way to do.
    static let notHere: Set<String> = [
        "agents", "approve", "battery", "bg", "branch", "browser", "btw", "clear", "commands", "config", "copy", "deny", "density", "details",
        "discard", "exit", "export", "focus", "handoff", "hatch", "history", "image", "import", "indicator", "journey", "login", "logs",
        "mouse", "palette", "paste", "pause", "pet", "platform", "plugins", "prompt", "queue", "quit", "redraw", "reload", "reload-mcp",
        "reload-skills", "restart", "resume", "rewind", "rollback", "save", "sessions", "sethome", "skin", "snapshot", "start", "statusbar", "steer",
        "subscription", "timestamps", "tools", "topic", "update", "verbose", "voice", "wake", "worktree",
    ]

    static func parse(_ r: JSONValue) -> [SlashCommand] {
        let meta = r["commands"].objectValue, options = r["sub"].objectValue, skills = r["skills"].objectValue
        var aliases: [String: [String]] = [:]
        for (alias, target) in r["canon"].objectValue {
            guard let target = target.stringValue, target.lowercased() != alias else { continue }
            aliases[target, default: []].append(String(alias.dropFirst()))
        }
        var seen: Set<String> = []
        return r["pairs"].arrayValue.compactMap { pair in
            let pair = pair.arrayValue
            guard let key = pair.first?.stringValue, key.hasPrefix("/"), key.count > 1, seen.insert(key.lowercased()).inserted else { return nil }
            let name = String(key.dropFirst())
            let description = pair.count > 1 ? pair[1].stringValue ?? "" : ""
            if let skill = skills[key] {
                return SlashCommand(name: name, detail: description, kind: .skill, usage: skill["usage"].intValue ?? 0,
                                    bundled: skill["origin"].stringValue == "bundled")
            }
            let m = meta[key] ?? .null
            // "terminal", "hidden", "settings"… are for other kinds of client. "advanced" only means rarely needed.
            if notHere.contains(name) || (m["desktop"].stringValue.map { $0 != "advanced" } ?? false) { return nil }
            let (detail, hint) = split(description, name)
            let allowed = m["desktop_subcommands"].arrayValue.compactMap(\.stringValue)
            return SlashCommand(name: name, detail: detail, hint: hint,
                                options: allowed.isEmpty ? (options[key]?.arrayValue ?? []).compactMap(\.stringValue) : allowed,
                                aliases: (aliases[key] ?? []).sorted())
        }
    }

    /// "Show a thing (usage: /thing [on|off])" → the description, and what goes after the name.
    static func split(_ description: String, _ name: String) -> (String, String?) {
        guard description.hasSuffix(")"), let at = description.range(of: "/\(name) ", options: .backwards),
              let open = description[..<at.lowerBound].lastIndex(of: "(") else { return (description, nil) }
        let hint = String(description[at.upperBound...].dropLast())
        guard hint.hasPrefix("<") || hint.hasPrefix("[") else { return (description, nil) }
        return (description[..<open].trimmingCharacters(in: .whitespaces), hint)
    }

    /// Output made for a terminal: colours and cursor moves removed, the layout kept.
    static func plain(_ text: String) -> String {
        text.replacing(/\u{1B}\[[0-9;?]*[ -\/]*[@-~]/, with: "")
            .replacing(/\u{1B}\][^\u{07}\u{1B}]*(?:\u{07}|\u{1B}\\)/, with: "")
            .replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
            .trimmingCharacters(in: .newlines)
    }
}

extension GatewayConnection {
    func slashCommands(_ profile: String) async throws -> [SlashCommand] {
        do { return SlashCatalog.parse(try await call("commands.catalog", ["profile": .string(profile)])) }
        catch let refusal as GatewayRefusal {
            // Servers from before there was a catalog.
            if refusal.code == -32601 { return [] }
            throw refusal.hermesError
        }
    }

    /// Run `line` in a chat. Some commands take as long as a turn does.
    func runSlash(_ profile: String, stored: String, line: SlashLine, skill: Bool) async throws -> SlashOutcome {
        let live = try await attach(profile, stored)
        var line = line, skill = skill
        do {
            if dialect == .standalone, line.name == "yolo" { return try await toggleYolo(profile, live: live.live, to: line.argument.lowercased()) }
            for _ in 0..<5 {
                let params: [String: JSONValue] = ["session_id": .string(live.live), "profile": .string(profile)]
                let named = params.merging(["name": .string(line.name), "arg": .string(line.argument)]) { $1 }
                let typed = params.merging(["command": .string(line.text)]) { $1 }
                let r: JSONValue
                if skill {
                    r = try await call("command.dispatch", named, timeout: 300)
                } else {
                    do { r = try await call("slash.exec", typed, timeout: 300) }
                    catch let refusal as GatewayRefusal where refusal.code == 4018 && refusal.message.contains("command.dispatch") {
                        r = try await call("command.dispatch", named, timeout: 300)
                    }
                }
                let notice = r["notice"].stringValue
                switch r["type"].stringValue {
                case "alias":
                    guard let target = r["target"].stringValue, var next = SlashLine(target.hasPrefix("/") ? target : "/" + target) else { break }
                    if !line.argument.isEmpty { next.argument += (next.argument.isEmpty ? "" : " ") + line.argument }
                    line = next
                    skill = false
                    continue
                case "send", "skill":
                    if let text = r["message"].stringValue, !text.isEmpty { return .message(text: text, display: r["display"].stringValue, notice: notice) }
                case "prefill":
                    return .prefill(r["message"].stringValue ?? "", notice: notice)
                default: break
                }
                let parts = [notice, r["output"].stringValue, r["warning"].stringValue].compactMap { $0 }.map(SlashCatalog.plain).filter { !$0.isEmpty }
                return .output(parts.joined(separator: "\n\n"))
            }
            throw HermesError.server(status: 400, message: "/\(line.name) leads back to itself.", code: nil)
        } catch let refusal as GatewayRefusal {
            if refusal.reason == "unsupported_command" {
                throw HermesError.server(status: 400, message: "This server doesn’t run /\(line.name) from an app.", code: refusal.reason)
            }
            throw refusal.hermesError
        }
    }

    /// `hermes serve` runs commands in a helper process, which can't switch this chat's approvals off.
    private func toggleYolo(_ profile: String, live: String, to value: String) async throws -> SlashOutcome {
        // Hermes toggles on any word it doesn't know, so only send it ones it does.
        guard ["", "on", "off"].contains(value) else {
            throw HermesError.server(status: 400, message: "Use /yolo on or /yolo off.", code: nil)
        }
        let r = try await call("config.set", ["session_id": .string(live), "profile": .string(profile), "key": .string("yolo"), "value": .string(value)])
        return .output(r["value"].stringValue == "1" ? "Approvals are off for this chat. Commands run without asking you." : "Approvals are on for this chat.")
    }

    /// Take back everything from your last message on. `row` is that message in the transcript.
    func undo(_ profile: String, stored: String, row: String) async throws {
        let live = try await attach(profile, stored)
        do {
            if dialect == .webapp {
                guard let id = Double(row) else { throw HermesError.server(status: 400, message: "This message can’t be taken back.", code: nil) }
                try await mutate(profile, stored, "rewind", ["target_message_id": .number(id)])
            } else {
                try await call("session.undo", ["session_id": .string(live.live), "profile": .string(profile)])
            }
        } catch let refusal as GatewayRefusal { throw refusal.hermesError }
    }

    /// Summarise the older part of the chat. What came of it, in words.
    func compress(_ profile: String, stored: String, focus: String) async throws -> String {
        let live = try await attach(profile, stored)
        do {
            let r: JSONValue
            if dialect == .webapp {
                r = try await mutate(profile, stored, "compress", focus.isEmpty ? [:] : ["focus": .string(focus)], timeout: 300)
            } else {
                var params: [String: JSONValue] = ["session_id": .string(live.live), "profile": .string(profile)]
                if !focus.isEmpty { params["focus_topic"] = .string(focus) }
                r = try await call("session.compress", params, timeout: 300)
            }
            let said = r["summary"].objectValue
            let lines = ["headline", "token_line", "note"].compactMap { said[$0]?.stringValue }.filter { !$0.isEmpty }
            if !lines.isEmpty { return lines.joined(separator: "\n") }
            let preview = r["lines"].arrayValue.compactMap(\.stringValue)
            if !preview.isEmpty { return SlashCatalog.plain(preview.joined(separator: "\n")) }
            if let text = r["summary"].stringValue ?? r["preview"].stringValue ?? r["report"].stringValue, !text.isEmpty { return SlashCatalog.plain(text) }
            if let before = r["before_messages"].intValue, let after = r["after_messages"].intValue { return "\(before) messages became \(after)." }
            return "The older part of this chat is now a summary."
        } catch let refusal as GatewayRefusal { throw refusal.hermesError }
    }
}

/// Running a skill sends its whole text, with what you typed at one end. Chats show what you typed.
enum SkillMessage {
    private static let opening = "[IMPORTANT: The user has invoked the \""
    private static let instruction = "The user has provided the following instruction alongside the skill invocation: "

    /// "/name what you asked", or nil if `text` isn't one.
    static func typed(_ text: String) -> String? {
        guard text.hasPrefix(opening) else { return nil }
        let rest = text.dropFirst(opening.count)
        guard let quote = rest.firstIndex(of: "\"") else { return nil }
        let name = String(rest[..<quote])
        guard !name.isEmpty else { return nil }
        var asked = ""
        if rest[quote...].hasPrefix("\" skill bundle,") {
            // A bundle starts with the instruction, then every skill in it.
            if let at = text.range(of: "\nUser instruction: ") { asked = String(text[at.upperBound...]).before("\n\n[Loaded as part of the ") }
        } else if let at = text.range(of: instruction, options: .backwards) {
            asked = String(text[at.upperBound...]).before("\n\n[Runtime note:")
        }
        asked = asked.trimmingCharacters(in: .whitespacesAndNewlines)
        let label = name.hasPrefix("/") ? name : "/" + name
        return asked.isEmpty ? label : label + " " + asked
    }
}

private extension String {
    func before(_ marker: String) -> String { range(of: marker).map { String(self[..<$0.lowerBound]) } ?? self }
}

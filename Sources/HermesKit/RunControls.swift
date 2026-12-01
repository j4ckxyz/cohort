import Foundation

/// Something the agent needs from you before it can go on: approve a command, or answer a question.
public struct RunPrompt: Sendable, Equatable, Identifiable {
    public enum Kind: String, Sendable { case approval, clarify }

    public var kind: Kind
    /// `prompt_id` (session authority) or `request_id`; nil on servers that don't number them.
    public var requestID: String?
    /// Which execution is asking. Servers with a session authority want it back with the answer.
    public var generation: Int?
    /// The command to approve, if there is one.
    public var command: String?
    /// Why it needs approval, or the question.
    public var text: String
    public var choices: [String]
    public var multiSelect = false

    public var id: String { requestID ?? "\(kind.rawValue):\(command ?? text)" }

    public init(kind: Kind, requestID: String? = nil, generation: Int? = nil, command: String? = nil,
                text: String, choices: [String], multiSelect: Bool = false) {
        self.kind = kind
        self.requestID = requestID
        self.generation = generation
        self.command = command
        self.text = text
        self.choices = choices
        self.multiSelect = multiSelect
    }

    /// An `approval.request` / `clarify.request` event.
    init?(event: String, _ o: [String: Any]) {
        guard let kind = Kind(rawValue: String(event.split(separator: ".").first ?? "")) else { return nil }
        self.init(kind: kind, o)
    }

    /// An entry of a run status' `pending_controls`.
    init?(_ json: JSONValue) {
        guard case .object(let o) = json, let kind = o["kind"]?.stringValue.flatMap(Kind.init) else { return nil }
        let raw = (try? JSONSerialization.jsonObject(with: JSONEncoder().encode(json))) as? [String: Any]
        self.init(kind: kind, raw ?? [:])
    }

    private init(kind: Kind, _ o: [String: Any]) {
        self.kind = kind
        requestID = o["prompt_id"] as? String ?? o["request_id"] as? String
        generation = o["execution_generation"] as? Int
        command = (o["command"] as? String).flatMap { $0.isEmpty ? nil : $0 }
        let described = o[kind == .clarify ? "question" : "description"] as? String ?? ""
        text = described.isEmpty ? (kind == .clarify ? "The agent has a question." : "The agent is asking for approval.") : described
        let offered = o["choices"] as? [String] ?? []
        choices = offered.isEmpty && kind == .approval ? ["once", "deny"] : offered
        multiSelect = o["multi_select"] as? Bool ?? false
    }
}

/// A model picked for one chat.
public struct ModelChoice: Sendable, Hashable, Codable {
    public var provider: String?
    public var model: String
    /// "minimal", "low", "medium", "high"…, "none" to turn reasoning off, nil for the model's default.
    public var effort: String?

    public static let efforts = ["none", "minimal", "low", "medium", "high"]

    public init(provider: String?, model: String, effort: String? = nil) {
        self.provider = provider
        self.model = model
        self.effort = effort
    }

    var body: [String: JSONValue] {
        var out: [String: JSONValue] = ["model": .string(model)]
        if let provider { out["provider"] = .string(provider) }
        if let effort {
            out["model_options"] = .object(["reasoning": .object(
                effort == "none" ? ["enabled": .bool(false)] : ["enabled": .bool(true), "effort": .string(effort)])])
        }
        return out
    }
}

/// `GET /api/model/options`: what the server can run, by provider.
public struct ModelOptions: Decodable, Sendable, Equatable {
    public struct Provider: Decodable, Sendable, Equatable, Identifiable {
        public var slug: String
        public var name: String
        public var models: [String]
        public var id: String { slug }

        enum CodingKeys: String, CodingKey { case slug, name, models }

        public init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            slug = try c.decode(String.self, forKey: .slug)
            name = (try? c.decodeIfPresent(String.self, forKey: .name)) ?? slug
            models = (try? c.decodeIfPresent([String].self, forKey: .models)) ?? []
        }
    }

    public var providers: [Provider]
    /// The profile's own default.
    public var model: String?
    public var provider: String?
}

public struct HermesSkill: Decodable, Sendable, Hashable, Identifiable {
    public var name: String
    public var description: String?
    public var category: String?
    public var id: String { (category ?? "") + "/" + name }
}

public struct HermesToolset: Decodable, Sendable, Hashable, Identifiable {
    public var name: String
    public var label: String?
    public var description: String?
    public var enabled: Bool?
    public var configured: Bool?
    public var tools: [String]?
    public var id: String { name }
}

struct HermesSkillList: Decodable { var data: [HermesSkill] }
struct HermesToolsetList: Decodable { var data: [HermesToolset] }

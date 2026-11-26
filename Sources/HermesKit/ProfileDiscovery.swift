import Foundation

/// Finding the other profiles ("bots") on a Hermes host.
///
/// The REST API server has no roster endpoint and its session rows carry no profile field; the
/// roster (`profiles.list`) lives on the gateway JSON-RPC surface, which needs a dashboard token.
/// Two things *are* available without any credential, and Cohort uses both:
///  - the dashboard's public `GET /api/status`, whose `profiles` array names every profile
///    (`parked_profiles` are not served and are skipped);
///  - `GET /p/<name>/health` on the API server, which answers 200 for a served profile and
///    `404 profile_unknown` otherwise — so a typed or discovered name can be confirmed.
///
/// Each profile authenticates with its *own* `API_SERVER_KEY` from `~/.hermes/profiles/<name>/.env`
/// (new profiles have none and fail closed with 401). Keys are read per request, so adding one takes
/// effect without restarting the gateway, and profiles holding the same string share a key.
public enum ProfileDiscovery {
    public static let defaultProfile = "default"

    /// Profile names served by the host behind `endpoint`, or nil when nothing could be learned.
    /// Always confirmed against the API server, so a stale dashboard can't invent bots.
    public static func discover(near endpoint: HermesEndpoint, dashboardURL: URL? = nil,
                                session: URLSession = .shared) async -> [String]? {
        var candidates: [URL] = []
        if let dashboardURL { candidates.append(dashboardURL) }
        if var comps = URLComponents(url: endpoint.baseURL, resolvingAgainstBaseURL: false) {
            comps.path = ""
            comps.port = nil                           // the dashboard usually sits on the default port
            if let u = comps.url { candidates.append(u) }
            comps.scheme = "http"; comps.port = 9119       // `hermes dashboard` default bind
            if let u = comps.url { candidates.append(u) }
        }
        candidates.append(endpoint.baseURL)            // some setups proxy both on one origin

        var names: [String]?
        for base in candidates {
            if let found = await statusProfiles(at: base, session: session) { names = found; break }
        }
        guard let names else { return nil }
        var confirmed: [String] = []
        await withTaskGroup(of: (String, Bool).self) { group in
            for name in names {
                group.addTask { (name, await exists(name, at: endpoint.baseURL, session: session)) }
            }
            for await (name, ok) in group where ok { confirmed.append(name) }
        }
        return confirmed.sorted { ($0 == defaultProfile ? "" : $0) < ($1 == defaultProfile ? "" : $1) }
    }

    /// `GET /p/<name>/health` — no credential needed.
    public static func exists(_ name: String, at baseURL: URL, session: URLSession = .shared) async -> Bool {
        let endpoint = HermesEndpoint(baseURL: baseURL, profile: name)
        var request = URLRequest(url: endpoint.url("/health"))
        request.timeoutInterval = 8
        guard let (_, response) = try? await session.data(for: request),
              let http = response as? HTTPURLResponse else { return false }
        return http.statusCode == 200
    }

    static func statusProfiles(at base: URL, session: URLSession) async -> [String]? {
        var comps = URLComponents(url: base, resolvingAgainstBaseURL: false)!
        comps.path = "/api/status"
        guard let url = comps.url else { return nil }
        var request = URLRequest(url: url)
        request.timeoutInterval = 6
        guard let (data, response) = try? await session.data(for: request, delegate: NoRedirects.shared),
              (response as? HTTPURLResponse)?.statusCode == 200,
              let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let profiles = obj["profiles"] as? [String], !profiles.isEmpty else { return nil }
        let parked = Set(obj["parked_profiles"] as? [String] ?? [])
        return profiles.filter { !parked.contains($0) }
    }

    /// "Research Bot" → "research-bot" (Hermes profile ids are lowercase `[a-z0-9_-]`).
    public static func profileID(from displayName: String) -> String {
        let lowered = displayName.lowercased().folding(options: .diacriticInsensitive, locale: .current)
        var out = ""
        for ch in lowered {
            if ch.isLetter && ch.isASCII || ch.isNumber && ch.isASCII || ch == "_" { out.append(ch) }
            else if ch == " " || ch == "-" || ch == "." { if !out.hasSuffix("-") { out.append("-") } }
        }
        return String(out.trimmingCharacters(in: CharacterSet(charactersIn: "-_")).prefix(64))
    }

    public static func isValidProfileID(_ id: String) -> Bool {
        id.wholeMatch(of: /[a-z0-9][a-z0-9_-]{0,63}/) != nil && id != "default"
    }

    /// The request Cohort sends the primary agent to make a new bot. The description is passed as
    /// data, not spliced into a shell command, so the agent quotes it itself.
    public static func createPrompt(profile: String, displayName: String, purpose: String) -> String {
        let purposeLine = purpose.trimmingCharacters(in: .whitespacesAndNewlines)
        return """
        Please create a new Hermes bot (profile) for me from the Cohort Mac app.

        1. Run: hermes profile create \(profile) --clone\(purposeLine.isEmpty ? "" : " --description <the description below, safely quoted>")
        2. Make sure ~/.hermes/profiles/\(profile)/.env has API_SERVER_KEY set to the same value as ~/.hermes/.env (--clone normally copies it). Never print the key.
        3. Check that /p/\(profile)/health on the API server returns 200. No restart should be needed.
        4. Reply with one short line: "Created \(profile)" or what went wrong.

        Display name: \(displayName)
        \(purposeLine.isEmpty ? "" : "Description: \(purposeLine)")
        """
    }

    /// What to paste to the agent so it creates a key for one profile.
    public static func keyPrompt(profile: String, host: String) -> String {
        """
        Please give the Hermes profile “\(profile)” its own API server key so I can connect to it from the Cohort Mac app:

        1. Generate a strong key (openssl rand -hex 32) and set API_SERVER_KEY to it in ~/.hermes/profiles/\(profile)/.env. It takes effect immediately — no gateway restart needed.
        2. Confirm https://\(host)/p/\(profile)/v1/models returns 200 with that key.
        3. Tell me where I can read the key. Don’t paste it into chat unless I ask.
        """
    }
}

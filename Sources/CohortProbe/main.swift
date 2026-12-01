import Foundation
import HermesKit

// cohort-probe — exercise HermesKit against a live Hermes API server from the terminal.
//
//   swift run cohort-probe [--env .env] [--url URL] [--profile NAME] [--sessions] [--jobs]
//                          [--messages SESSION_ID] [--chat "text"] [--raw-sessions]
//   swift run cohort-probe --gateway URL --username-file F --password-file F [--write] [--lab]
//
// The first form reads HERMES_API_ENDPOINT / HERMES_API_KEY (and HERMES_KEY_<PROFILE>) from the env file.

func loadEnv(_ path: String) -> [String: String] {
    guard let text = try? String(contentsOfFile: path, encoding: .utf8) else { return [:] }
    var out: [String: String] = [:]
    for line in text.split(whereSeparator: \.isNewline) {
        let l = line.trimmingCharacters(in: .whitespaces)
        guard !l.hasPrefix("#"), let eq = l.firstIndex(of: "=") else { continue }
        var v = String(l[l.index(after: eq)...]).trimmingCharacters(in: .whitespaces)
        if v.count >= 2, v.first == "\"" || v.first == "'", v.last == v.first { v = String(v.dropFirst().dropLast()) }
        out[String(l[..<eq]).trimmingCharacters(in: .whitespaces)] = v
    }
    return out
}

nonisolated(unsafe) var args = Array(CommandLine.arguments.dropFirst())
func flag(_ name: String) -> Bool { if let i = args.firstIndex(of: name) { args.remove(at: i); return true }; return false }
func option(_ name: String) -> String? {
    guard let i = args.firstIndex(of: name), i + 1 < args.count else { return nil }
    let v = args[i + 1]; args.removeSubrange(i...i + 1); return v
}

// Signing in to a gateway reads no env file.
if let gateway = option("--gateway") {
    func read(_ path: String?) -> String? {
        path.flatMap { try? String(contentsOfFile: $0, encoding: .utf8) }?.trimmingCharacters(in: .whitespacesAndNewlines)
    }
    guard let username = read(option("--username-file")), let password = read(option("--password-file")),
          let url = try? HermesEndpoint.parse(gateway).baseURL else { print("needs --username-file and --password-file"); exit(2) }
    setvbuf(stdout, nil, _IOLBF, 0)
    let ok = await GatewayCheck(url: url, username: username, password: password, write: flag("--write"), lab: flag("--lab"),
                                profile: option("--profile"), verbose: flag("--verbose")).run()
    exit(ok ? 0 : 1)
}

let env = loadEnv(option("--env") ?? ".env").merging(ProcessInfo.processInfo.environment) { file, _ in file }
let profile = option("--profile") ?? env["HERMES_PROFILE"]
let urlString = option("--url") ?? env["HERMES_API_ENDPOINT"] ?? env["HERMES_HERMES_API_ENDPOINT"] ?? ""
let key = profile.flatMap { env["HERMES_KEY_\($0.uppercased().replacingOccurrences(of: "-", with: "_"))"] } ?? env["HERMES_API_KEY"] ?? ""
let showSessions = flag("--sessions"), showJobs = flag("--jobs"), rawSessions = flag("--raw-sessions"), showConversations = flag("--conversations")
let messagesFor = option("--messages"), chatText = option("--chat")

func fail(_ error: Error) -> Never {
    if let h = error as? HermesError {
        print("✗ \(h.errorDescription ?? "")\n  \(h.recoverySuggestion ?? "")\n  [\(h)]")
    } else {
        print("✗ \(error)")
    }
    exit(1)
}

do {
    let endpoint = try HermesEndpoint.parse(urlString, profile: profile)
    let client = HermesClient(endpoint: endpoint, apiKey: key)
    print("→ \(endpoint.displayHost)\(endpoint.profile.map { " /p/\($0)" } ?? "") (key …\(key.suffix(4)))")
    let info = try await client.negotiate()
    print("✓ Hermes \(info.version ?? "?") · agent “\(info.agentModelName)” · tier \(info.tier.rawValue) · jobs \(info.canListJobs)")
    if let note = info.limitationNote { print("  note: \(note)") }

    if showSessions || rawSessions, info.canBrowseHistory {
        var all: [HermesSession] = []
        var offset = 0
        while offset < 1000 {
            let page = try await client.listSessions(limit: 200, offset: offset)
            all += page.data
            if page.has_more != true || page.data.isEmpty { break }
            offset += page.data.count
        }
        var counts: [SessionKind: Int] = [:]
        var sources: [String: Int] = [:]
        for s in all { counts[SessionClassifier.kind(of: s), default: 0] += 1; sources[s.source ?? "nil", default: 0] += 1 }
        print("✓ \(all.count) sessions · " + SessionKind.allCases.map { "\($0.rawValue)=\(counts[$0] ?? 0)" }.joined(separator: " "))
        print("  sources: " + sources.sorted { $0.value > $1.value }.map { "\($0.key)=\($0.value)" }.joined(separator: " "))
        let df = DateFormatter(); df.dateFormat = "MM-dd HH:mm"
        for s in all.prefix(rawSessions ? 200 : 25) {
            let kind = SessionClassifier.kind(of: s)
            let when = s.activityDate.map(df.string(from:)) ?? "--"
            let preview = (s.preview ?? "").replacingOccurrences(of: "\n", with: " ").prefix(50)
            print(String(format: "  %-12@ %@ %-10@ msgs=%-3d %@ | %@ | end=%@",
                         kind.rawValue as NSString, when as NSString, (s.source ?? "-") as NSString, s.message_count ?? -1,
                         String(s.title ?? "∅").prefix(40) as NSString, String(preview) as NSString, (s.end_reason ?? "-") as NSString)
                  + "  [\(s.id)]")
        }
    }

    if showConversations, info.canBrowseHistory {
        let start = Date()
        let (all, active, _) = try await client.listConversations(probing: HermesClient.conversationalSources)
        let convs = all.filter(SessionClassifier.isUserFacing).sorted { ($0.activityDate ?? .distantPast) > ($1.activityDate ?? .distantPast) }
        print(String(format: "✓ %d sessions fetched, %d conversations, active sources %@ (%.1fs)", all.count, convs.count,
                     active.sorted().joined(separator: ",") as NSString, Date().timeIntervalSince(start)))
        let df = DateFormatter(); df.dateFormat = "MM-dd HH:mm"
        for s in convs.prefix(15) {
            print("  \(s.activityDate.map(df.string(from:)) ?? "--") \((s.source ?? "-").padding(toLength: 10, withPad: " ", startingAt: 0)) \(String((s.title ?? s.preview ?? "∅").prefix(60)))")
        }
    }

    if showJobs {
        do {
            let jobs = try await client.listJobs()
            print("✓ \(jobs.count) jobs")
            for j in jobs { print("  \(j.isPaused ? "⏸" : "⏱") \(j.displayName) — \(j.scheduleDisplay ?? "?") [\(j.id)]") }
        } catch { print("  jobs: \((error as? HermesError)?.fullMessage ?? "\(error)")") }
    }

    if let sid = messagesFor {
        let msgs = try await client.messages(sessionID: sid).messages
        print("✓ \(msgs.count) messages, \(msgs.filter(\.isConversational).count) conversational")
        for m in msgs.prefix(40) {
            print("  [\(m.role)\(m.display_kind.map { "/\($0)" } ?? "")] \(m.text.replacingOccurrences(of: "\n", with: " ").prefix(100))")
        }
    }

    if let text = chatText {
        let sessionID: String
        if info.canBrowseHistory {
            sessionID = try await client.createSession(title: "Cohort probe").id
        } else {
            sessionID = "cohort_probe_\(Int(Date().timeIntervalSince1970))"
        }
        print("→ chat in \(sessionID): \(text)")
        var reply = ""
        for try await e in client.streamChat(sessionID: sessionID, message: text, server: info) {
            switch e {
            case .delta(let d): reply += d; print(d, terminator: ""); fflush(stdout)
            case .toolStarted(let n, _): print("\n  ⚙︎ \(n)…")
            case .completed: print("\n✓ completed (\(reply.count) chars)")
            default: break
            }
        }
    }
} catch {
    fail(error)
}

import Foundation

/// A bot the gateway serves.
public struct GatewayProfile: Sendable, Hashable {
    public var name: String
    public var displayName: String?
    public var isDefault: Bool
    /// Switched off on the server (`hermes -p <name> gateway stop`).
    public var isParked: Bool
}

/// How a server says it's doing.
public struct GatewayStatus: Sendable, Hashable {
    public var version: String?
    /// The day that version was released, e.g. "2026.9.24".
    public var releaseDate: String?
    /// The part of Hermes that runs Discord, Telegram and the routines.
    public var isRunning: Bool?
    /// Chat platforms (Discord, Telegram…) set up there, and how many are connected.
    public var platforms: Int?
    public var connectedPlatforms: Int?

    init(_ json: JSONValue) {
        version = json["version"].stringValue
        releaseDate = json["release_date"].stringValue
        isRunning = json["gateway_running"].boolValue
        connectedPlatforms = json["components"]["platforms"]["connected"].intValue
        platforms = json["components"]["platforms"]["configured"].intValue
    }
}

/// A refusal from the gateway's JSON-RPC.
struct GatewayRefusal: Error, Sendable {
    var code: Int
    var message: String
    var reason: String?

    var hermesError: HermesError {
        switch reason {
        case "permission_denied": .forbidden(message)
        case "SESSION_OWNER_BUSY", "SESSION_NOT_OWNED", "SESSION_OWNER_UNCONFIRMED", "session_busy":
            .server(status: 409, message: message, code: reason)
        default: .server(status: 400, message: message, code: reason)
        }
    }
}

/// One sign-in to a Hermes gateway, shared by every bot on it.
///
/// Signing in with a username and password yields session cookies, which the server renews as they're
/// used. Cohort keeps those (never the password) and sends them only to the address you entered. Chat
/// runs over one WebSocket at `/api/ws`, opened with a single-use ticket; lists, history and edits are
/// plain requests. Redirects are refused throughout.
///
/// Two kinds of server answer here and differ in how a turn is run (see `GatewayRuns.swift`):
/// - **webapp**: the gateway's own listener, where turns survive restarts and have durable ids.
/// - **standalone**: `hermes dashboard` / `hermes serve`.
public actor GatewayConnection {
    public enum Dialect: String, Sendable { case webapp, standalone }

    public nonisolated let baseURL: URL
    private let http: URLSession
    private let sockets: URLSession
    public private(set) var cookies: [String: String]
    /// The cookies changed and should be saved.
    private let onCookies: @Sendable ([String: String]) -> Void

    // Socket.
    private var socket: URLSessionWebSocketTask?
    private var opening: Task<Int, Error>?
    /// Counts sockets, so anything learned on an older one can be told apart.
    private(set) var generation = 0
    private(set) var dialect: Dialect?
    private(set) var processEpoch: String?
    private var lastHeard = Date.distantPast
    private var nextCall = 0
    /// Files on their way over the socket.
    private var uploading = 0
    private struct Waiting { var continuation: CheckedContinuation<JSONValue, Error>; var apply: ((JSONValue) -> Void)? }
    private var waiting: [Int: Waiting] = [:]
    private var watchers: [UUID: AsyncStream<Void>.Continuation] = [:]
    private var keeper: Task<Void, Never>?
    private var signedOut = false
    private var roster: (asked: Date, answer: Task<(profiles: [GatewayProfile], version: String?), Error>)?
    /// How far the server's clock is ahead of this Mac's, from response dates.
    private(set) var clockOffset: TimeInterval = 0

    // Runs (GatewayRuns.swift).
    var lives: [String: GatewayLive] = [:]
    var liveKeys: [String: String] = [:]
    var attaching: [String: Task<Void, Error>] = [:]
    var runs: [String: GatewayRun] = [:]

    static let pingInterval: Duration = .seconds(20)

    public init(baseURL: URL, cookies: [String: String] = [:],
                onCookies: @escaping @Sendable ([String: String]) -> Void = { _ in }) {
        self.baseURL = baseURL
        self.cookies = cookies
        self.onCookies = onCookies
        let config = URLSessionConfiguration.ephemeral
        config.httpShouldSetCookies = false     // sent by hand, so they can't leak into another request
        config.httpCookieAcceptPolicy = .never
        config.httpMaximumConnectionsPerHost = 3
        config.timeoutIntervalForRequest = 40
        config.timeoutIntervalForResource = HermesClient.turnTimeout
        config.httpAdditionalHeaders = ["User-Agent": "Cohort/1.0 (macOS)", "Accept": "application/json"]
        http = URLSession(configuration: config)
        let ws = URLSessionConfiguration.ephemeral
        ws.httpShouldSetCookies = false
        ws.httpCookieAcceptPolicy = .never
        ws.timeoutIntervalForRequest = 30
        ws.httpAdditionalHeaders = ["User-Agent": "Cohort/1.0 (macOS)"]
        sockets = URLSession(configuration: ws, delegate: NoRedirects.shared, delegateQueue: nil)
    }

    var isOpen: Bool { socket != nil }
    nonisolated var host: String { HermesEndpoint(baseURL: baseURL).displayHost }

    // MARK: Signing in

    public func signIn(username: String, password: String) async throws {
        signedOut = false
        let body: JSONValue = .object(["provider": .string("basic"), "username": .string(username), "password": .string(password)])
        let (status, data, response) = try await raw("POST", "/auth/password-login", body: body, signedIn: false)
        switch status {
        case 200..<300:
            guard response.value(forHTTPHeaderField: "Set-Cookie")?.contains("hermes_") == true, !cookies.isEmpty else {
                throw HermesError.notHermes(detail: "It accepted the sign-in but didn’t start a session.")
            }
            roster = nil
            if keeper != nil {   // it may be waiting out a long pause
                keeper?.cancel()
                keeper = Task { await self.keepOpen() }
            }
        case 401, 403: throw await isAPIServer() ? HermesError.apiServerNotGateway : HermesError.signInRejected
        case 429: throw HermesError.signInLimited
        case 300..<400:
            throw HermesError.notHermes(detail: "It redirected to \(response.value(forHTTPHeaderField: "Location") ?? "another address").")
        case 404, 405:
            throw await isAPIServer() ? HermesError.apiServerNotGateway
                : HermesError.notHermes(detail: "It has no username and password sign-in.")
        case 502, 504: throw HermesError.unreachable(host: host, reason: "A proxy answered with HTTP \(status), but the Hermes gateway behind it isn’t responding.")
        default:
            let (message, code) = HermesClient.errorMessage(data)
            throw HermesError.server(status: status, message: message, code: code)
        }
    }

    private func isAPIServer() async -> Bool {
        guard let (status, data, _) = try? await raw("GET", "/health"), status == 200 else { return false }
        return (try? JSONDecoder().decode(HermesHealth.self, from: data))?.platform == "hermes-agent"
    }

    /// End the session on the server too, and stop talking to it.
    public func signOut() async {
        _ = try? await raw("POST", "/auth/logout")
        signedOut = true
        cookies = [:]
        close()
        keeper?.cancel()
        keeper = nil
    }

    /// Drop the connection without signing out.
    public func close() {
        socket?.cancel(with: .normalClosure, reason: nil)
        lost(generation, HermesError.cancelled)
    }

    // MARK: Requests

    /// A request to this server's own origin only.
    private func raw(_ method: String, _ path: String, query: [URLQueryItem] = [], body: JSONValue? = nil,
                     timeout: TimeInterval? = nil, signedIn: Bool = true, upload: (body: Data, type: String)? = nil) async throws -> (Int, Data, HTTPURLResponse) {
        var r = URLRequest(url: HermesEndpoint(baseURL: baseURL).url(path, query: query))
        r.httpMethod = method
        if let timeout { r.timeoutInterval = timeout }
        if let body {
            r.setValue("application/json", forHTTPHeaderField: "Content-Type")
            r.httpBody = try JSONEncoder().encode(body)
        }
        if let upload {
            r.setValue(upload.type, forHTTPHeaderField: "Content-Type")
            r.httpBody = upload.body
        }
        if signedIn, !cookies.isEmpty {
            r.setValue(cookies.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" }.joined(separator: "; "), forHTTPHeaderField: "Cookie")
        }
        do {
            let (data, response) = try await http.data(for: r, delegate: NoRedirects.shared)
            guard let response = response as? HTTPURLResponse else { throw HermesError.decoding("No HTTP response") }
            adopt(response)
            return (response.statusCode, data, response)
        } catch let e as URLError {
            throw HermesError.from(e, host: host)
        } catch is CancellationError {
            throw HermesError.cancelled
        }
    }

    /// Take on renewed cookies. When the server clears them (a refusal does), they're kept: some
    /// refusals pass, and then the sign-in carries on without asking for the password.
    private func adopt(_ response: HTTPURLResponse) {
        if let s = response.value(forHTTPHeaderField: "Date"), let date = Self.httpDate.date(from: s) { clockOffset = date.timeIntervalSinceNow }
        guard !signedOut, let headers = response.allHeaderFields as? [String: String], let url = response.url else { return }
        var new = cookies
        for c in HTTPCookie.cookies(withResponseHeaderFields: headers, for: url) where c.name.contains("hermes_") {
            let value = c.value.trimmingCharacters(in: CharacterSet(charactersIn: "\""))
            if !value.isEmpty, c.expiresDate.map({ $0 > .now }) ?? true { new[c.name] = value }
        }
        guard new != cookies else { return }
        cookies = new
        onCookies(new)
    }

    private static let httpDate: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = TimeZone(identifier: "GMT")
        f.dateFormat = "EEE, dd MMM yyyy HH:mm:ss zzz"
        return f
    }()

    func request(_ method: String, _ path: String, query: [URLQueryItem] = [], body: JSONValue? = nil,
                 timeout: TimeInterval? = nil, upload: (body: Data, type: String)? = nil) async throws -> Data {
        guard !cookies.isEmpty else { throw HermesError.signInExpired }
        var (status, data, response) = try await raw(method, path, query: query, body: body, timeout: timeout, upload: upload)
        if Self.refused(status, response) {
            // A refused request wasn't carried out, so it's safe to repeat. One more try tells a moment's
            // refusal from a session that has ended. Hermes ends them all when it changes its signing key:
            // with none set, at every restart and every plugin reload (0.23.5).
            try await Task.sleep(for: Self.refusalPause)
            guard !signedOut else { throw HermesError.signInExpired }
            (status, data, response) = try await raw(method, path, query: query, body: body, timeout: timeout, upload: upload)
        }
        if let error = failure(status, data, response) { throw error }
        return data
    }

    /// A file's bytes, straight to disk. Yours to move or delete.
    func download(_ path: String, query: [URLQueryItem]) async throws -> URL {
        guard !cookies.isEmpty else { throw HermesError.signInExpired }
        var (file, response) = try await rawDownload(path, query)
        if Self.refused(response.statusCode, response) {
            try? FileManager.default.removeItem(at: file)
            try await Task.sleep(for: Self.refusalPause)
            guard !signedOut else { throw HermesError.signInExpired }
            (file, response) = try await rawDownload(path, query)
        }
        if (200..<300).contains(response.statusCode) { return file }
        defer { try? FileManager.default.removeItem(at: file) }
        throw failure(response.statusCode, (try? Data(contentsOf: file)) ?? Data(), response) ?? HermesError.decoding("No file")
    }

    private func rawDownload(_ path: String, _ query: [URLQueryItem]) async throws -> (URL, HTTPURLResponse) {
        var r = URLRequest(url: HermesEndpoint(baseURL: baseURL).url(path, query: query))
        r.setValue("*/*", forHTTPHeaderField: "Accept")
        r.setValue(cookies.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" }.joined(separator: "; "), forHTTPHeaderField: "Cookie")
        do {
            let (file, response) = try await http.download(for: r, delegate: NoRedirects.shared)
            guard let response = response as? HTTPURLResponse else { throw HermesError.decoding("No HTTP response") }
            adopt(response)
            return (file, response)
        } catch let e as URLError {
            throw HermesError.from(e, host: host)
        } catch is CancellationError {
            throw HermesError.cancelled
        }
    }

    private func failure(_ status: Int, _ data: Data, _ response: HTTPURLResponse) -> HermesError? {
        let (message, code) = HermesClient.errorMessage(data)
        switch status {
        case 200..<300: return nil
        case _ where Self.refused(status, response): return .signInExpired
        case 300..<400:
            return .notHermes(detail: "It redirected to \(response.value(forHTTPHeaderField: "Location") ?? "another address").")
        case 403: return .forbidden(message)
        case 429: return .rateLimited(retryAfter: response.value(forHTTPHeaderField: "Retry-After").flatMap(Int.init))
        case 502, 504:
            return .unreachable(host: host, reason: "A proxy (such as Tailscale Serve or nginx) answered with HTTP \(status), but the Hermes gateway behind it isn’t responding.")
        default: return .server(status: status, message: message, code: code)
        }
    }

    static let refusalPause: Duration = .milliseconds(700)

    private static func refused(_ status: Int, _ response: HTTPURLResponse) -> Bool {
        status == 401 || ((300..<400).contains(status) && response.value(forHTTPHeaderField: "Location")?.contains("/login") == true)
    }

    func json(_ method: String, _ path: String, query: [URLQueryItem] = [], body: JSONValue? = nil,
              timeout: TimeInterval? = nil) async throws -> JSONValue {
        let data = try await request(method, path, query: query, body: body, timeout: timeout)
        guard let value = try? JSONSerialization.jsonObject(with: data, options: .fragmentsAllowed) else {
            throw HermesClient.looksLikeHTML(data) ? HermesError.notHermes(detail: "It answered with a web page instead of JSON.")
                : HermesError.decoding("\(path) isn’t JSON")
        }
        return JSONValue(any: value)
    }

    /// Hermes' public status page.
    private func status() async -> JSONValue {
        guard let (status, data, _) = try? await raw("GET", "/api/status", timeout: 15), status == 200 else { return .null }
        return JSONValue(any: try? JSONSerialization.jsonObject(with: data))
    }

    /// Nil while the server can't be reached.
    public func serverStatus() async -> GatewayStatus? {
        let json = await status()
        return json == .null ? nil : GatewayStatus(json)
    }

    /// The bots, and Hermes' version. Asked once for all the bots that connect at the same moment.
    func servedProfiles() async throws -> (profiles: [GatewayProfile], version: String?) {
        if let roster, Date.now.timeIntervalSince(roster.asked) < 10 { return try await roster.answer.value }
        let task = Task { () async throws -> (profiles: [GatewayProfile], version: String?) in
            let rows = try await self.call("profiles.list", ["include_sessions": .bool(false)])["profiles"].arrayValue
            let status = await self.status()
            let parked = Set(status["parked_profiles"].arrayValue.compactMap(\.stringValue))
            let profiles: [GatewayProfile] = rows.compactMap { p in
                guard let name = p["name"].stringValue else { return nil }
                let shown = p["display_name"].stringValue ?? ""
                return GatewayProfile(name: name, displayName: shown.isEmpty ? nil : shown,
                                      isDefault: p["is_default"].boolValue ?? (name == "default"), isParked: parked.contains(name))
            }
            return (profiles, status["version"].stringValue)
        }
        roster = (.now, task)
        do { return try await task.value } catch {
            roster = nil
            throw (error as? GatewayRefusal)?.hermesError ?? error
        }
    }

    public func profiles() async throws -> [GatewayProfile] { try await servedProfiles().profiles }

    /// Make a new bot with the same settings, skills and accounts as `source`, but none of its chat
    /// connections (two bots can't share a Discord token).
    public func createProfile(_ name: String, from source: String, description: String) async throws {
        var body: [String: JSONValue] = ["name": .string(name), "clone_from": .string(source)]
        if !description.isEmpty { body["description"] = .string(description) }
        _ = try await request("POST", "/api/profiles", body: .object(body), timeout: 180)
        roster = nil
    }

    // MARK: Socket

    /// The socket's generation, opening it first if need be.
    @discardableResult
    func connected() async throws -> Int {
        if socket != nil { return generation }
        if let opening { return try await opening.value }
        let task = Task { try await self.open() }
        opening = task
        defer { opening = nil }
        return try await task.value
    }

    private func open(again: Bool = true) async throws -> Int {
        guard let ticket = try await json("POST", "/api/auth/ws-ticket", timeout: 20)["ticket"].stringValue else {
            throw HermesError.incompatibleVersion(serverVersion: nil, reason: "It doesn’t offer the connection Cohort uses.")
        }
        var comps = URLComponents(url: HermesEndpoint(baseURL: baseURL).url("/api/ws"), resolvingAgainstBaseURL: false)!
        comps.scheme = comps.scheme == "https" ? "wss" : "ws"
        var r = URLRequest(url: comps.url!)
        r.setValue("hermes-gateway-v1, hermes-gateway-ticket.\(ticket)", forHTTPHeaderField: "Sec-WebSocket-Protocol")
        let ws = sockets.webSocketTask(with: r)
        ws.maximumMessageSize = 64 << 20
        ws.resume()
        let ready: JSONValue
        do {
            ready = try await withTimeout(20) { try Self.decode(try await ws.receive()) }
        } catch let e as HermesError {
            ws.cancel()
            throw e
        } catch {
            ws.cancel()
            let status = (ws.response as? HTTPURLResponse)?.statusCode
            if status == 401 || status == 403 {
                // Tickets don't outlive the process that gave them: if the gateway restarted in between,
                // a new one works, or says the session has ended.
                if again, !signedOut {
                    try await Task.sleep(for: Self.refusalPause)
                    return try await open(again: false)
                }
                throw HermesError.forbidden("The gateway refused the live connection (HTTP \(status!)).")
            }
            throw (error as? URLError).map { HermesError.from($0, host: host) }
                ?? HermesError.unreachable(host: host, reason: "The live connection couldn’t be opened.")
        }
        guard ready["method"].stringValue == "event", ready["params"]["type"].stringValue == "gateway.ready" else {
            ws.cancel()
            throw HermesError.incompatibleVersion(serverVersion: nil, reason: "Its live connection speaks a protocol this app doesn’t know.")
        }
        generation += 1
        socket = ws
        lastHeard = .now
        dialect = ready["params"]["payload"]["session_authority"].boolValue == true ? .webapp : .standalone
        processEpoch = ready["params"]["payload"]["replay_epoch"].stringValue
        let mine = generation
        Task {
            do {
                while true {
                    let frame = try Self.decode(try await ws.receive())
                    self.received(frame, mine)
                }
            } catch {
                self.lost(mine, (error as? URLError).map { HermesError.from($0, host: self.host) } ?? HermesError.unreachable(host: self.host, reason: "The live connection dropped."))
            }
        }
        Task {
            // A dead peer (sleep, a moved network) never closes the socket by itself.
            while self.socket === ws {
                ws.sendPing { error in if error == nil { Task { await self.heard(mine) } } }
                try? await Task.sleep(for: Self.pingInterval)
                // Nothing gets through behind a large file that's still going up.
                if self.uploading > 0 { self.lastHeard = .now }
                if self.socket === ws, Date.now.timeIntervalSince(self.lastHeard) > 50 {
                    return self.lost(mine, HermesError.unreachable(host: self.host, reason: "The live connection stopped answering."))
                }
            }
        }
        _ = try await call("client.capabilities", ["server_requests": .bool(true)])
        return mine
    }

    private func heard(_ which: Int) { if which == generation { lastHeard = .now } }

    private static func decode(_ message: URLSessionWebSocketTask.Message) throws -> JSONValue {
        let data: Data = switch message { case .string(let s): Data(s.utf8); case .data(let d): d; @unknown default: Data() }
        return JSONValue(any: try? JSONSerialization.jsonObject(with: data))
    }

    private func received(_ frame: JSONValue, _ from: Int) {
        guard from == generation else { return }
        lastHeard = .now
        if let method = frame["method"].stringValue {
            if method == "event" {
                let p = frame["params"]
                switch p["type"].stringValue ?? "" {
                case "sessions.changed": watchers.values.forEach { $0.yield() }
                case let type: handle(event: type, p)
                }
            } else if let id = frame["id"].stringValue {
                handle(request: method, id: id, frame["params"])
            }
            return
        }
        guard let id = frame["id"].intValue, let w = waiting.removeValue(forKey: id) else { return }
        if case .object(let e) = frame["error"] {
            w.continuation.resume(throwing: GatewayRefusal(code: e["code"]?.intValue ?? 0, message: e["message"]?.stringValue ?? "The gateway refused.",
                                                           reason: e["data"]?["reason"].stringValue))
        } else {
            // Before any frame that follows it is looked at.
            w.apply?(frame["result"])
            w.continuation.resume(returning: frame["result"])
        }
    }

    private func lost(_ which: Int, _ error: HermesError) {
        guard which == generation, let old = socket else { return }
        old.cancel(with: .goingAway, reason: nil)
        socket = nil
        let failed = waiting
        waiting = [:]
        for w in failed.values { w.continuation.resume(throwing: error) }
        socketClosed()
    }

    /// Call a JSON-RPC method. `apply` runs the moment the answer arrives, before any later event.
    /// `file` becomes one of the parameters, as a `data:` URL.
    @discardableResult
    func call(_ method: String, _ params: [String: JSONValue] = [:], file: (param: String, url: URL)? = nil, timeout: Double = 40,
              apply: ((JSONValue) -> Void)? = nil) async throws -> JSONValue {
        if socket == nil { try await connected() }
        nextCall += 1
        let id = nextCall
        let mark = UUID().uuidString
        var params = params
        if let file { params[file.param] = .string(mark) }
        let frame: JSONValue = .object(["jsonrpc": .string("2.0"), "id": .number(Double(id)), "method": .string(method), "params": .object(params)])
        var text = String(decoding: try JSONEncoder().encode(frame), as: UTF8.self)
        if let file { text = try await Self.put(file.url, at: mark, in: text) }
        guard let ws = socket else { throw HermesError.unreachable(host: host, reason: "The live connection dropped.") }
        if file != nil { uploading += 1 }
        defer { if file != nil { uploading -= 1 } }
        let timer = Task {
            // What waits behind a file gets its time once that is through.
            repeat { try await Task.sleep(for: .seconds(timeout)) } while file == nil && self.uploading > 0
            self.fail(id, HermesError.unreachable(host: self.host, reason: "The gateway didn’t answer in time."))
        }
        defer { timer.cancel() }
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { c in
                waiting[id] = Waiting(continuation: c, apply: apply)
                // Only a file is given up on: anything else is a moment's wait for knowing whether it arrived.
                if file != nil, Task.isCancelled { return fail(id, HermesError.cancelled) }
                Task {
                    do { try await ws.send(.string(text)) } catch {
                        self.fail(id, HermesError.unreachable(host: self.host, reason: "The live connection dropped."))
                    }
                }
            }
        } onCancel: {
            if file != nil { Task { await self.fail(id, HermesError.cancelled) } }
        }
    }

    /// Base64 needs no escaping, so it goes straight into the encoded frame.
    @concurrent private nonisolated static func put(_ file: URL, at mark: String, in frame: String) async throws -> String {
        let parts = frame.components(separatedBy: mark)
        let data = try Data(contentsOf: file, options: .mappedIfSafe)
        var out = Data()
        out.reserveCapacity(frame.utf8.count + data.count / 3 * 4 + 64)
        out.append(Data((parts[0] + "data:application/octet-stream;base64,").utf8))
        out.append(data.base64EncodedData())
        out.append(Data(parts[1].utf8))
        return String(decoding: out, as: UTF8.self)
    }

    private func fail(_ id: Int, _ error: Error) { waiting.removeValue(forKey: id)?.continuation.resume(throwing: error) }

    /// Answer something the server asked.
    func answer(_ id: String, result: JSONValue? = nil, code: Int = 0, message: String = "") async throws {
        guard let ws = socket else { throw HermesError.unreachable(host: host, reason: "The live connection dropped.") }
        var frame: [String: JSONValue] = ["jsonrpc": .string("2.0"), "id": .string(id)]
        if let result { frame["result"] = result } else { frame["error"] = .object(["code": .number(Double(code)), "message": .string(message)]) }
        try await ws.send(.string(String(decoding: try JSONEncoder().encode(JSONValue.object(frame)), as: UTF8.self)))
    }

    // MARK: Change notices

    /// Fires when chats change, and whenever the connection (re)opens. Keeps the connection open.
    public func changes() -> AsyncStream<Void> {
        let id = UUID()
        let (stream, continuation) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        watchers[id] = continuation
        continuation.onTermination = { _ in Task { await self.stopWatching(id) } }
        if keeper == nil { keeper = Task { await self.keepOpen() } }
        return stream
    }

    private func stopWatching(_ id: UUID) {
        watchers[id] = nil
        if watchers.isEmpty { keeper?.cancel(); keeper = nil }
    }

    private func keepOpen() async {
        var delay = 1.0
        while !Task.isCancelled {
            if socket != nil {
                delay = 1
                try? await Task.sleep(for: .seconds(2))
                continue
            }
            do {
                try await connected()
                watchers.values.forEach { $0.yield() }
            } catch {
                // Nothing to retry until someone signs in again.
                if case HermesError.signInExpired = error { delay = 60 }
                try? await Task.sleep(for: .seconds(delay))
                delay = min(60, delay * 2)
            }
        }
    }
}

func withTimeout<T: Sendable>(_ seconds: Double, _ body: @escaping @Sendable () async throws -> T) async throws -> T {
    try await withThrowingTaskGroup(of: T.self) { group in
        group.addTask { try await body() }
        group.addTask {
            try await Task.sleep(for: .seconds(seconds))
            throw HermesError.unreachable(host: "the server", reason: "The connection timed out.")
        }
        defer { group.cancelAll() }
        return try await group.next()!
    }
}

extension GatewayConnection {
    func socket(isOpenOn which: Int) -> Bool { isOpen && generation == which }
}

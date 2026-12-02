import AppKit
import CryptoKit
import HermesKit
import Observation

/// Images shown in chats, plus the files your agents attach to replies.
///
/// - Web images are fetched once and cached on disk.
/// - `data:` images are decoded in place.
/// - Agent attachments (`MEDIA:/path` on the Hermes host) come from the gateway when they're needed.
///   The API server has no file endpoint: it inlines image attachments only in a *live* reply, so
///   Cohort keeps those bytes, keyed by host and path, and shows them whenever that path appears again.
@MainActor
@Observable
public final class MediaStore {
    public enum Phase { case loading, loaded(NSImage), failed }

    private(set) var phases: [String: Phase] = [:]
    private(set) var captured: [String: URL] = [:]
    private(set) var youTubeTitles: [String: (title: String, author: String?)] = [:]

    @ObservationIgnored private var requestedTitles: Set<String> = []
    @ObservationIgnored private var fetches: [String: Task<Void, Never>] = [:]
    /// Files that were asked for and didn't come.
    private(set) var problems: [String: FileProblem] = [:]
    /// Files being downloaded because someone clicked.
    private(set) var downloading: Set<String> = []
    /// Videos downloaded to play here.
    private(set) var playable: [String: URL] = [:]
    @ObservationIgnored private let filesDir = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first?.appending(path: "Files")
    @ObservationIgnored private let imageDir: URL?
    @ObservationIgnored private let capturedDir: URL?
    @ObservationIgnored private let session: URLSession = {
        let config = URLSessionConfiguration.default
        config.timeoutIntervalForRequest = 20
        config.httpAdditionalHeaders = ["User-Agent": "Mozilla/5.0 (Macintosh) Cohort"]
        return URLSession(configuration: config)
    }()
    static let maxBytes = 25 * 1024 * 1024

    public init(capturedDirectory: URL?) {
        let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first?.appending(path: "Images")
        imageDir = caches
        // No app data folder (previews, snapshots): keep captures for this run only.
        capturedDir = (capturedDirectory ?? FileManager.default.temporaryDirectory.appending(path: "Cohort-\(UUID().uuidString)"))
            .appending(path: "Media")
        for dir in [imageDir, capturedDir].compactMap({ $0 }) {
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        loadCapturedIndex()
        tidyFiles()
    }

    // MARK: Images

    /// Current state for an image URL; starts loading it the first time (safe to call from `body`).
    func phase(for url: URL) -> Phase {
        let key = Self.key(url.absoluteString)
        if let p = phases[key] { return p }
        phases[key] = .loading
        Task { await load(url, key: key) }
        return .loading
    }

    private func load(_ url: URL, key: String) async {
        let image: NSImage?
        switch url.scheme {
        case "data":
            image = MessageContent.decodeDataURL(url.absoluteString).0.flatMap(NSImage.init(data:))
        case "file":
            image = NSImage(contentsOf: url)
        default:
            let file = imageDir?.appending(path: key)
            if let file, let cached = NSImage(contentsOf: file) {
                image = cached
            } else if let (data, response) = try? await session.data(from: url, upTo: Self.maxBytes),
                      (response as? HTTPURLResponse).map({ (200..<300).contains($0.statusCode) }) ?? true,
                      let fetched = NSImage(data: data) {
                if let file { try? data.write(to: file) }
                image = fetched
            } else {
                image = nil
            }
        }
        // Tracking pixels, spacers and broken images just disappear.
        guard let image, image.isValid, image.size.width >= 24, image.size.height >= 24 else {
            phases[key] = .failed
            return
        }
        phases[key] = .loaded(image)
    }

    // MARK: Agent attachments captured from live replies

    public func capturedFile(path: String, host: String) -> URL? { captured[Self.key(host + "\u{0}" + path)] }

    func capture(_ data: Data, mime: String?, path: String, host: String) {
        guard let dir = capturedDir, data.count <= Self.maxBytes else { return }
        let key = Self.key(host + "\u{0}" + path)
        let ext = (path as NSString).pathExtension.isEmpty ? Self.ext(for: mime) : (path as NSString).pathExtension
        let file = dir.appending(path: key + "." + ext)
        do {
            try data.write(to: file, options: .atomic)
            captured[key] = file
            saveCapturedIndex()
        } catch {}
    }

    // MARK: Files on the server

    enum FileProblem: Equatable {
        /// It's gone, or Hermes won't hand it over: asking again by itself won't help.
        case refused(String)
        case failed(String)

        var message: String { switch self { case .refused(let m), .failed(let m): m } }
    }

    static func fileKey(_ path: String, _ host: String) -> String { key(host + "\u{0}" + path) }
    func problem(path: String, host: String) -> FileProblem? { problems[Self.fileKey(path, host)] }
    func isDownloading(path: String, host: String) -> Bool { downloading.contains(Self.fileKey(path, host)) }
    func playableFile(path: String, host: String) -> URL? { playable[Self.fileKey(path, host)] }

    /// Get a picture from the server it's on. The work outlives the view that asked: a row is replaced
    /// when its reply ends, and that mustn't cut the picture off. `again` asks even if it was refused before.
    func fetch(path: String, host: String, from client: any HermesTransport, again: Bool = false) async {
        let key = Self.fileKey(path, host)
        guard captured[key] == nil else { return }
        if let going = fetches[key] { return await going.value }
        if !again, case .refused? = problems[key] { return }
        let task = Task {
            for wait in Self.retryWaits {
                do {
                    let file = try await client.file(atPath: path)
                    defer { try? FileManager.default.removeItem(at: file) }
                    let size = (try? file.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0
                    if size > Self.maxBytes { problems[key] = .refused(Self.tooBig) }
                    else if let data = try? Data(contentsOf: file), Self.isPicture(data) {
                        capture(data, mime: nil, path: path, host: host)
                        problems[key] = nil
                    } else { problems[key] = .refused(Self.notAPicture) }
                    break
                } catch {
                    problems[key] = Self.problem(for: error)
                    guard case .failed? = problems[key], let wait else { break }
                    try? await Task.sleep(for: wait)
                }
            }
            fetches[key] = nil
        }
        fetches[key] = task
        await task.value
    }

    static let tooBig = String(localized: "Too big to show here"), notAPicture = String(localized: "Can’t be shown here")
    private static let retryWaits: [Duration?] = [.seconds(1), .seconds(4), nil]

    private static func isPicture(_ data: Data) -> Bool {
        CGImageSourceCreateWithData(data as CFData, nil).map { CGImageSourceGetCount($0) > 0 } ?? false
    }

    private static func problem(for error: Error) -> FileProblem {
        switch error as? HermesError {
        case .server(404, _, _)?: .refused(String(localized: "No longer on the server"))
        case .forbidden?: .refused(String(localized: "Hermes keeps this file private"))
        case .server(400..<500, let message, _)?: .refused(message.isEmpty ? String(localized: "Hermes refused it") : message)
        case .unsupported?: .refused(String(localized: "This server can’t send files"))
        default: .failed(String(localized: "Couldn’t download it"))
        }
    }

    /// The file under its own name, to open, copy or save: the picture that's shown, or else a fresh download.
    func localFile(path: String, host: String, from client: any HermesTransport) async throws -> URL {
        let key = Self.fileKey(path, host)
        guard let folder = filesDir?.appending(path: key) else { throw CocoaError(.fileWriteUnknown) }
        let dest = folder.appending(path: Self.fileName(path))
        let fm = FileManager.default
        func put(_ place: (URL) throws -> Void) throws -> URL {
            try fm.createDirectory(at: folder, withIntermediateDirectories: true)
            try? fm.removeItem(at: dest)
            try place(dest)
            return dest
        }
        if let shown = captured[key] { return try put { try fm.copyItem(at: shown, to: $0) } }
        downloading.insert(key)
        defer { downloading.remove(key) }
        do {
            let file = try await client.file(atPath: path)
            let url = try put { try fm.moveItem(at: file, to: $0) }
            problems[key] = nil
            return url
        } catch {
            problems[key] = Self.problem(for: error)
            throw error
        }
    }

    func play(path: String, host: String, from client: any HermesTransport) async {
        guard !isDownloading(path: path, host: host), let url = try? await localFile(path: path, host: host, from: client) else { return }
        playable[Self.fileKey(path, host)] = url
    }

    /// Hermes caches uploads as `doc_<hash>_<original name>` or `web-<hash>-<original name>`; this is the original name.
    static func fileName(_ path: String) -> String {
        let name = (path as NSString).lastPathComponent
            .replacingOccurrences(of: #"^(?:(?:doc|img|file|audio|video|voice)_[0-9a-f]{8,}_|web-[0-9a-f]{16}-)(?=.)"#, with: "", options: .regularExpression)
        return name.isEmpty || name == "/" || name == "." || name == ".." ? "File" : name
    }

    /// Downloads from a while ago. They can always be had again.
    private func tidyFiles() {
        guard let filesDir, let all = try? FileManager.default.contentsOfDirectory(at: filesDir, includingPropertiesForKeys: [.contentModificationDateKey]) else { return }
        for folder in all where (try? folder.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate).map({ $0.timeIntervalSinceNow < -7 * 86_400 }) ?? false {
            try? FileManager.default.removeItem(at: folder)
        }
    }

    private var indexURL: URL? { capturedDir?.appending(path: "index.json") }

    private func loadCapturedIndex() {
        guard let indexURL, let data = try? Data(contentsOf: indexURL),
              let index = try? JSONDecoder().decode([String: String].self, from: data), let dir = capturedDir else { return }
        for (key, name) in index {
            let file = dir.appending(path: name)
            if FileManager.default.fileExists(atPath: file.path) { captured[key] = file }
        }
    }

    private func saveCapturedIndex() {
        guard let indexURL else { return }
        let index = captured.mapValues(\.lastPathComponent)
        if let data = try? JSONEncoder().encode(index) { try? data.write(to: indexURL, options: .atomic) }
    }

    // MARK: YouTube

    /// Title and channel from YouTube's public oEmbed endpoint (no key, no cookies).
    func youTubeTitle(_ id: String) -> (title: String, author: String?)? {
        if let t = youTubeTitles[id] { return t }
        guard !requestedTitles.contains(id) else { return nil }
        requestedTitles.insert(id)
        Task {
            var c = URLComponents(string: "https://www.youtube.com/oembed")!
            c.queryItems = [.init(name: "url", value: "https://www.youtube.com/watch?v=\(id)"), .init(name: "format", value: "json")]
            guard let url = c.url, let (data, _) = try? await session.data(from: url),
                  let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
                  let title = obj["title"] as? String else { return }
            youTubeTitles[id] = (title, obj["author_name"] as? String)
        }
        return nil
    }

    // MARK: Helpers

    static func key(_ s: String) -> String {
        SHA256.hash(data: Data(s.utf8)).prefix(16).map { String(format: "%02x", $0) }.joined()
    }

    static func ext(for mime: String?) -> String {
        switch mime {
        case "image/jpeg": "jpg"
        case "image/gif": "gif"
        case "image/webp": "webp"
        case "image/bmp": "bmp"
        default: "png"
        }
    }
}

extension URLSession {
    /// What's at `url`, or nothing if there's more of it than `limit`: the download stops there.
    ///
    /// `data(from:)` reads whatever the server sends into memory before anyone can look at its size,
    /// and a link in a message can point at a file of any size, or at something that never ends.
    @concurrent nonisolated func data(from url: URL, upTo limit: Int) async throws -> (Data, URLResponse)? {
        let (bytes, response) = try await bytes(from: url)
        guard response.expectedContentLength <= Int64(limit) else {
            bytes.task.cancel()
            return nil
        }
        var data = Data()
        if response.expectedContentLength > 0 { data.reserveCapacity(Int(response.expectedContentLength)) }
        for try await byte in bytes {
            data.append(byte)
            if data.count > limit {
                bytes.task.cancel()
                return nil
            }
        }
        return (data, response)
    }
}

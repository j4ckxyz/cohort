import AVKit
import HermesKit
import SwiftUI
import UniformTypeIdentifiers
import WebKit

/// Media under a message: photos, videos, YouTube and attachments, stacked on the sender's side.
struct MediaStack: View {
    let media: [MediaRef]
    let agent: AgentState
    let alignment: HorizontalAlignment

    var body: some View {
        VStack(alignment: alignment, spacing: 8) {
            ForEach(media) { ref in
                MediaView(ref: ref, agent: agent)
            }
        }
    }
}

struct MediaView: View {
    @Environment(AppModel.self) private var model
    let ref: MediaRef
    let agent: AgentState
    /// Clicked to load this one from the web.
    @State private var load = false

    /// Only what's on this Mac or in the message itself shows without asking the web for it.
    private func loads(_ url: URL) -> Bool {
        load || model.appearance.loadWebMedia || url.scheme != "http" && url.scheme != "https"
    }

    /// "my-server" for my-server.tailnet.ts.net, the address itself for an IP.
    static func shortHost(_ url: URL) -> String {
        guard let host = url.host() else { return String(localized: "your server") }
        if host.allSatisfy({ $0.isNumber || $0 == "." || $0 == ":" }) { return host }
        return String(host.split(separator: ".").first ?? Substring(host))
    }

    var body: some View {
        switch ref {
        case .image(let url):
            if loads(url) { InlineImage(url: url) } else { WebMediaChip(url: url, kind: .image) { load = true } }
        case .video(let url):
            if loads(url) { InlineVideo(url: url) } else { WebMediaChip(url: url, kind: .video) { load = true } }
        case .youtube(let id):
            if load || model.appearance.loadWebMedia {
                YouTubeCard(id: id)
            } else if let url = URL(string: "https://www.youtube.com/watch?v=\(id)") {
                WebMediaChip(url: url, kind: .video) { load = true }
            }
        case .serverFile(let path, let kind):
            let host = agent.account.endpoint.displayHost
            let file = ServerFile(path: path, kind: kind, agent: agent, model: model)
            if let local = model.media.capturedFile(path: path, host: host) {
                if kind == .video { InlineVideo(url: local) } else { InlineImage(url: local, file: file) }
            } else if let video = model.media.playableFile(path: path, host: host) {
                InlineVideo(url: video, file: file, playNow: true)
            } else {
                ServerFileChip(path: model.shown(path), kind: kind, host: model.shown(Self.shortHost(agent.account.endpoint.baseURL)), file: file)
                    // A gateway hands over its pictures whenever they're asked for; an API server never does.
                    // Asked again when the connection comes back.
                    .task(id: "\(agent.connection == .connected) \(path)") {
                        guard kind == .image, file.canDownload, agent.connection == .connected else { return }
                        await model.media.fetch(path: path, host: host, from: agent.client)
                    }
            }
        case .attachedFile(let name, let kind):
            ServerFileChip(path: model.shown(name), kind: kind, host: "", file: nil)
        }
    }
}

/// A file on the server, and what can be done with it here.
struct ServerFile {
    let path: String
    let kind: MediaKind
    let agent: AgentState
    let model: AppModel

    var host: String { agent.account.endpoint.displayHost }
    /// The API server has no way to hand over a file.
    var canDownload: Bool { agent.account.signIn != nil }
    var name: String { MediaStore.fileName(path) }

    /// AVKit plays these.
    var playsHere: Bool { ["mp4", "mov", "m4v"].contains((path as NSString).pathExtension.lowercased()) }

    /// Types that only show something. An agent can be tricked into sending a script or an app, and
    /// opening one of those would run it, so anything else is saved and left to you.
    var isSafeToOpen: Bool {
        guard let type = UTType(filenameExtension: (path as NSString).pathExtension.lowercased()) else { return false }
        if [UTType.executable, .script, .html, .svg, .xml, .playlist].contains(where: type.conforms(to:)) { return false }
        if [UTType.image, .audiovisualContent, .pdf, .plainText, .rtf, .json, .commaSeparatedText, .epub].contains(where: type.conforms(to:)) { return true }
        // Word, Excel and PowerPoint without macros.
        return ["docx", "xlsx", "pptx"].contains((path as NSString).pathExtension.lowercased())
            || type.identifier == "net.daringfireball.markdown"
    }

    func open() {
        guard isSafeToOpen else { return save() }
        with { url in
            if !NSWorkspace.shared.open(url) { model.alert = .init(title: String(localized: "No app on this Mac opens “\(model.shown(name))”."), message: String(localized: "You can save it instead.")) }
        }
    }

    /// For pasting into Finder, Mail or another app.
    func copy() {
        with { url in
            NSPasteboard.general.clearContents()
            var objects: [any NSPasteboardWriting] = [url as NSURL]
            if kind == .image, let image = NSImage(contentsOf: url) {
                // One item with both, so Finder takes the file and an image editor the picture.
                let item = NSPasteboardItem()
                item.setString(url.absoluteString, forType: .fileURL)
                if let png = image.pngData { item.setData(png, forType: .png) }
                objects = [item]
            }
            NSPasteboard.general.writeObjects(objects)
        }
    }

    func save() {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = name
        panel.canCreateDirectories = true
        guard panel.runModal() == .OK, let dest = panel.url else { return }
        with { url in
            let fm = FileManager.default
            do {
                if fm.fileExists(atPath: dest.path) { try fm.removeItem(at: dest) }
                try fm.copyItem(at: url, to: dest)
            } catch { model.alert = .init(title: String(localized: "“\(model.shown(dest.lastPathComponent))” couldn’t be saved."), message: error.localizedDescription) }
        }
    }

    /// Show it without opening another app.
    func quickLook(in window: WindowState) { with { window.quickLook = $0 } }

    func copyPath() {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(path, forType: .string)
    }

    private func with(_ use: @escaping (URL) -> Void) {
        guard !model.media.isDownloading(path: path, host: host) else { return }
        Task {
            // Why it couldn't be had shows on the chip.
            if let url = try? await model.media.localFile(path: path, host: host, from: agent.client) { use(url) }
        }
    }
}

/// Stands in for a picture or video from the web until you ask for it, so that showing a message
/// contacts nobody.
private struct WebMediaChip: View {
    enum Kind { case image, video }
    @Environment(AppModel.self) private var model
    let url: URL
    let kind: Kind
    let load: () -> Void

    var body: some View {
        Button(action: load) {
            HStack(spacing: 10) {
                Image(systemName: kind == .image ? "photo" : "play.rectangle").font(.title3).foregroundStyle(.secondary)
                VStack(alignment: .leading, spacing: 1) {
                    Text(kind == .image ? "Load Image" : "Load Video").fontWeight(.medium)
                    Text(model.shown(url.host() ?? "From the web")).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .background(.fill.tertiary, in: .rect(cornerRadius: 12, style: .continuous))
            .contentShape(.rect(cornerRadius: 12))
        }
        .buttonStyle(.plain)
        .help("Load from \(model.shown(url.absoluteString))")
        .contextMenu {
            Button("Open in Browser") { NSWorkspace.shared.open(url) }
            Button("Copy Address") {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(url.absoluteString, forType: .string)
            }
        }
    }
}

// MARK: - Images

private let mediaMaxWidth: CGFloat = 380
private let mediaCorner: CGFloat = 16

struct InlineImage: View {
    @Environment(AppModel.self) private var model
    @Environment(WindowState.self) private var window: WindowState?
    let url: URL
    /// Where it came from, for a picture from the server.
    var file: ServerFile?
    @State private var hovering = false

    var body: some View {
        switch model.media.phase(for: url) {
        case .loading:
            RoundedRectangle(cornerRadius: mediaCorner, style: .continuous)
                .fill(.fill.tertiary)
                .frame(width: 240, height: 150)
                .overlay { ProgressView().controlSize(.small) }
                .accessibilityLabel("Loading image")
        case .failed:
            EmptyView()
        case .loaded(let image):
            let size = fitted(image.size)
            Image(nsImage: image)
                .resizable()
                .interpolation(.high)
                .frame(width: size.width, height: size.height)
                .clipShape(.rect(cornerRadius: mediaCorner, style: .continuous))
                .overlay {
                    RoundedRectangle(cornerRadius: mediaCorner, style: .continuous).strokeBorder(.separator.opacity(0.6), lineWidth: 0.5)
                }
                .shadow(color: .black.opacity(hovering ? 0.18 : 0.08), radius: hovering ? 8 : 4, y: 2)
                .scaleEffect(hovering ? 1.01 : 1)
                .animation(.smooth(duration: 0.2), value: hovering)
                .onHover { hovering = $0 }
                .onTapGesture { open(image) }
                .contextMenu {
                    Button("Open", action: { open(image) })
                    if url.isFileURL, let window { Button("Quick Look") { window.quickLook = url } }
                    Button("Copy Image") {
                        if let file { return file.copy() }
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.writeObjects([image])
                    }
                    Button("Save Image…") { if let file { file.save() } else { save(image) } }
                    if let file {
                        Divider()
                        Button("Copy Path", action: file.copyPath)
                    }
                    if url.scheme?.hasPrefix("http") == true {
                        Divider()
                        Button("Copy Image Address") {
                            NSPasteboard.general.clearContents()
                            NSPasteboard.general.setString(url.absoluteString, forType: .string)
                        }
                    }
                }
                .onDrag { dragged(image) }
                .help(url.scheme?.hasPrefix("http") == true ? url.absoluteString : file.map { model.shown($0.name) } ?? "Image")
                .accessibilityLabel("Image")
                .accessibilityAddTraits(.isButton)
        }
    }

    private func fitted(_ s: CGSize) -> CGSize {
        guard s.width > 0, s.height > 0 else { return CGSize(width: 240, height: 150) }
        let scale = min(1, mediaMaxWidth / s.width, 340 / s.height)
        return CGSize(width: max(60, s.width * scale), height: max(40, s.height * scale))
    }

    /// Web images open in the browser; everything else opens in Preview.
    private func open(_ image: NSImage) {
        if url.scheme?.hasPrefix("http") == true { NSWorkspace.shared.open(url); return }
        if let file { return file.open() }
        if url.isFileURL { NSWorkspace.shared.open(url); return }
        let file = FileManager.default.temporaryDirectory.appending(path: "Image.png")
        if let png = image.pngData { try? png.write(to: file); NSWorkspace.shared.open(file) }
    }

    private func dragged(_ image: NSImage) -> NSItemProvider {
        guard url.isFileURL, let provider = NSItemProvider(contentsOf: url) else { return NSItemProvider(object: image) }
        if let file { provider.suggestedName = (file.name as NSString).deletingPathExtension }
        return provider
    }

    private func save(_ image: NSImage) {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = url.lastPathComponent.isEmpty || url.scheme == "data" ? "Image.png" : url.lastPathComponent
        panel.allowedContentTypes = [.png, .jpeg, .image]
        guard panel.runModal() == .OK, let dest = panel.url else { return }
        if url.isFileURL { try? FileManager.default.copyItem(at: url, to: dest) } else { try? image.pngData?.write(to: dest) }
    }
}

extension NSImage {
    var pngData: Data? {
        guard let tiff = tiffRepresentation, let rep = NSBitmapImageRep(data: tiff) else { return nil }
        return rep.representation(using: .png, properties: [:])
    }
}

// MARK: - Video

struct InlineVideo: View {
    @Environment(AppModel.self) private var model
    let url: URL
    var file: ServerFile?
    /// It was downloaded because you pressed play.
    var playNow = false
    @State private var player: AVPlayer?
    @State private var poster: NSImage?
    @State private var aspect: CGFloat = 16 / 9

    var body: some View {
        let width = min(mediaMaxWidth, aspect >= 1 ? mediaMaxWidth : 340 * aspect)
        ZStack {
            if let player {
                PlayerView(player: player)
            } else {
                Rectangle().fill(.black)
                if let poster { Image(nsImage: poster).resizable().scaledToFill() }
                PlayButton { play() }
            }
        }
        .frame(width: width, height: width / aspect)
        .clipShape(.rect(cornerRadius: mediaCorner, style: .continuous))
        .overlay(alignment: .bottomLeading) {
            if player == nil {
                Label(url.isFileURL ? "Video" : model.shown(url.host() ?? "Video"), systemImage: "film")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 8).padding(.vertical, 4)
                    .glassEffect(.regular, in: .capsule)
                    .padding(8)
            }
        }
        .contextMenu {
            Button("Open") { NSWorkspace.shared.open(url) }
            if let file {
                Button("Copy", action: file.copy)
                Button("Save As…", action: file.save)
                Button("Copy Path", action: file.copyPath)
            }
            if !url.isFileURL {
                Button("Copy Video Address") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(url.absoluteString, forType: .string)
                }
            }
        }
        .task(id: url) { await loadPoster() }
        .onAppear { if CohortDebug.autoplayMedia || playNow, player == nil { play() } }
        .onDisappear { player?.pause() }
        .accessibilityLabel("Video")
    }

    private func play() {
        let p = AVPlayer(url: url)
        player = p
        p.play()
    }

    private func loadPoster() async {
        let asset = AVURLAsset(url: url)
        if let track = try? await asset.loadTracks(withMediaType: .video).first,
           let (size, transform) = try? await track.load(.naturalSize, .preferredTransform) {
            let r = size.applying(transform)
            if abs(r.width) > 0, abs(r.height) > 0 { aspect = max(0.5, min(2.4, abs(r.width) / abs(r.height))) }
        }
        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: 800, height: 800)
        if let (cg, _) = try? await generator.image(at: CMTime(seconds: 0.5, preferredTimescale: 600)) {
            poster = NSImage(cgImage: cg, size: .zero)
        }
    }
}

/// AppKit's own player (inline controls, full screen, Picture in Picture).
private struct PlayerView: NSViewRepresentable {
    let player: AVPlayer

    func makeNSView(context: Context) -> AVPlayerView {
        let view = AVPlayerView()
        view.player = player
        view.controlsStyle = .inline
        view.allowsPictureInPicturePlayback = true
        view.showsFullScreenToggleButton = true
        view.videoGravity = .resizeAspect
        return view
    }

    func updateNSView(_ view: AVPlayerView, context: Context) {
        if view.player !== player { view.player = player }
    }

    static func dismantleNSView(_ view: AVPlayerView, coordinator: ()) {
        view.player?.pause()
    }
}

/// A Liquid Glass play button, as on video thumbnails in Photos.
private struct PlayButton: View {
    let action: () -> Void
    var body: some View {
        Button(action: action) {
            Image(systemName: "play.fill")
                .font(.system(size: 22, weight: .semibold))
                .foregroundStyle(.white)
                .offset(x: 2)
                .frame(width: 58, height: 58)
                .glassEffect(.regular.interactive(), in: .circle)
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Play")
    }
}

// MARK: - YouTube

struct YouTubeCard: View {
    @Environment(AppModel.self) private var model
    let id: String
    @State private var playing = false

    private var watchURL: URL { URL(string: "https://www.youtube.com/watch?v=\(id)")! }

    var body: some View {
        let width = mediaMaxWidth
        VStack(alignment: .leading, spacing: 0) {
            ZStack {
                if playing {
                    YouTubePlayer(id: id)
                } else {
                    Rectangle().fill(.black)
                    if case .loaded(let thumb) = model.media.phase(for: URL(string: "https://i.ytimg.com/vi/\(id)/hqdefault.jpg")!) {
                        Image(nsImage: thumb).resizable().scaledToFill()
                    }
                    PlayButton { playing = true }
                }
            }
            .frame(width: width, height: width * 9 / 16)
            .clipped()

            HStack(spacing: 8) {
                VStack(alignment: .leading, spacing: 1) {
                    Text(model.media.youTubeTitle(id)?.title ?? "YouTube video")
                        .font(.callout.weight(.semibold))
                        .lineLimit(2)
                    Text(model.media.youTubeTitle(id)?.author.map { "\($0) · YouTube" } ?? "YouTube")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer(minLength: 4)
                Button { NSWorkspace.shared.open(watchURL) } label: {
                    Image(systemName: "arrow.up.forward.app")
                }
                .buttonStyle(.borderless)
                .help("Open in Browser")
                .accessibilityLabel("Open in Browser")
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 9)
            .frame(width: width, alignment: .leading)
            .background(.regularMaterial)
        }
        .clipShape(.rect(cornerRadius: mediaCorner, style: .continuous))
        .overlay { RoundedRectangle(cornerRadius: mediaCorner, style: .continuous).strokeBorder(.separator.opacity(0.6), lineWidth: 0.5) }
        .contextMenu {
            Button("Open in Browser") { NSWorkspace.shared.open(watchURL) }
            Button("Copy Link") {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(watchURL.absoluteString, forType: .string)
            }
        }
        .onAppear { if CohortDebug.autoplayMedia { playing = true } }
        .accessibilityElement(children: .combine)
    }
}

/// YouTube's privacy-enhanced embed, loaded only after you press play.
struct YouTubePlayer: NSViewRepresentable {
    let id: String

    func makeNSView(context: Context) -> WKWebView {
        let config = WKWebViewConfiguration()
        config.mediaTypesRequiringUserActionForPlayback = []
        config.websiteDataStore = .nonPersistent()
        let web = WKWebView(frame: .zero, configuration: config)
        web.setValue(false, forKey: "drawsBackground")
        // YouTube refuses embeds without a referring origin (error 153), so give the page one (a reserved .invalid name).
        let html = """
        <!doctype html><html><head><meta name="viewport" content="width=device-width,initial-scale=1">
        <meta name="referrer" content="strict-origin-when-cross-origin">
        <style>html,body{margin:0;height:100%;background:#000;overflow:hidden}iframe{border:0;width:100%;height:100%}</style></head>
        <body><iframe src="https://www.youtube-nocookie.com/embed/\(id)?autoplay=1&playsinline=1&rel=0"
        allow="autoplay; encrypted-media; picture-in-picture; fullscreen" allowfullscreen
        referrerpolicy="strict-origin-when-cross-origin"></iframe></body></html>
        """
        web.loadHTMLString(html, baseURL: URL(string: "https://cohort.invalid/"))
        return web
    }

    func updateNSView(_ web: WKWebView, context: Context) {}

    static func dismantleNSView(_ web: WKWebView, coordinator: ()) {
        web.loadHTMLString("", baseURL: nil)
    }
}

// MARK: - Files that stay on the server

struct ServerFileChip: View {
    @Environment(AppModel.self) private var model
    let path: String
    let kind: MediaKind
    let host: String
    /// Nil for a document Cohort sent as text, rather than a file stored on the server.
    let file: ServerFile?
    @Environment(WindowState.self) private var window: WindowState?
    @State private var explaining = false
    @State private var hovering = false

    private var name: String { MediaStore.fileName(path) }

    private var style: (symbol: String, tint: Color, label: String) {
        switch kind {
        case .image: ("photo.fill", .orange, String(localized: "Image"))
        case .video: ("film.fill", .pink, String(localized: "Video"))
        case .audio: ("waveform", .red, String(localized: "Audio"))
        case .document: ("doc.text.fill", .blue, String(localized: "Document"))
        case .file: ("doc.fill", .gray, String(localized: "File"))
        }
    }

    private var downloading: Bool { file.map { model.media.isDownloading(path: $0.path, host: $0.host) } ?? false }
    private var problem: MediaStore.FileProblem? { file.flatMap { model.media.problem(path: $0.path, host: $0.host) } }

    private var detail: String {
        guard let file else { return String(localized: "\(style.label) · sent as text") }
        if downloading { return String(localized: "Downloading…") }
        if !file.canDownload { return String(localized: "\(style.label) on \(host) · Can’t open") }
        if let problem { return problem.message }
        return String(localized: "\(style.label) on \(host)")
    }

    var body: some View {
        if let file {
            Button { click(file) } label: { label }
                .buttonStyle(.plain)
                .onHover { hovering = $0 }
                .help(help(file))
                .contextMenu {
                    if file.canDownload {
                        Button(file.isSafeToOpen ? "Open" : "Save As…") { file.isSafeToOpen ? file.open() : file.save() }
                        if let window, file.isSafeToOpen { Button("Quick Look") { file.quickLook(in: window) } }
                        if file.isSafeToOpen { Button("Save As…", action: file.save) }
                        Button("Copy", action: file.copy)
                        Divider()
                    }
                    Button("Copy Path", action: file.copyPath)
                }
                .popover(isPresented: $explaining, arrowEdge: .bottom) { WhyNot(host: host) }
        } else {
            label
                .help("\(path)\n\nCohort sent this document’s text with the message.")
                .contextMenu {
                    Button("Copy Name") {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(path, forType: .string)
                    }
                }
        }
    }

    private var label: some View {
        HStack(spacing: 10) {
            GlassSymbol(systemName: style.symbol, tint: style.tint, size: 34, squircle: true)
            VStack(alignment: .leading, spacing: 1) {
                Text(name)
                    .font(.callout.weight(.medium))
                    .lineLimit(1)
                    .truncationMode(.middle)
                Text(detail)
                    .font(.caption)
                    .foregroundStyle(problem != nil && !downloading ? AnyShapeStyle(.orange) : AnyShapeStyle(.secondary))
                    .lineLimit(1)
            }
            if let file {
                Spacer(minLength: 6)
                trailing(file)
            }
        }
        .padding(.leading, 8)
        .padding(.trailing, 14)
        .padding(.vertical, 8)
        .frame(maxWidth: 320, alignment: .leading)
        .background(hovering ? AnyShapeStyle(.fill) : AnyShapeStyle(.fill.secondary), in: .rect(cornerRadius: 14, style: .continuous))
        .contentShape(.rect(cornerRadius: 14))
        .accessibilityElement(children: .combine)
    }

    @ViewBuilder private func trailing(_ file: ServerFile) -> some View {
        if downloading {
            ProgressView().controlSize(.small)
        } else {
            Image(systemName: !file.canDownload ? "info.circle" : problem != nil ? "arrow.clockwise.circle"
                  : kind == .video && file.playsHere ? "play.circle" : "arrow.down.circle")
                .font(.system(size: 17))
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)
        }
    }

    private func click(_ file: ServerFile) {
        if !file.canDownload { explaining = true }
        else if kind == .video, file.playsHere { Task { await model.media.play(path: file.path, host: file.host, from: file.agent.client) } }
        else if kind == .image, problem != nil, !tooBig { Task { await model.media.fetch(path: file.path, host: file.host, from: file.agent.client, again: true) } }
        else { file.open() }
    }

    /// A picture that can't show in the chat still opens in another app.
    private var tooBig: Bool { if case .refused(let m)? = problem { m == MediaStore.tooBig || m == MediaStore.notAPicture } else { false } }

    private func help(_ file: ServerFile) -> String {
        if !file.canDownload { return "\(path)\n\nClick to see why Cohort can’t show it." }
        return "\(path)\n\n" + (kind == .video && file.playsHere ? "Click to play it." : file.isSafeToOpen ? "Click to open it." : "Click to save it on this Mac.")
    }

    /// What an API key can't do, and what can.
    private struct WhyNot: View {
        @Environment(AppModel.self) private var model
        @Environment(\.dismiss) private var dismiss
        let host: String

        var body: some View {
            VStack(alignment: .leading, spacing: 10) {
                Text("This file is on \(host)").font(.headline)
                Text("You’re connected with an API key, and Hermes doesn’t let one download files. Sign in with your username and password instead, at your server’s Webapp or dashboard address, and pictures show in your chats. Your bots and chats stay as they are.")
                    .fixedSize(horizontal: false, vertical: true)
                    .foregroundStyle(.secondary)
                HStack {
                    Spacer()
                    Button("Sign In…") {
                        dismiss()
                        model.presentingAddServer = true
                    }
                    .buttonStyle(.borderedProminent)
                }
            }
            .padding(16)
            .frame(width: 320)
        }
    }
}

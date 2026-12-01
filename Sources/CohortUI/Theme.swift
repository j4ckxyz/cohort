import AppKit
import Observation
import SwiftUI

/// Colour of your own message bubbles.
public enum BubbleColor: String, CaseIterable, Identifiable, Sendable {
    case accent, bot, blue, purple, pink, red, orange, yellow, green, graphite

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .accent: String(localized: "System Accent")
        case .bot: String(localized: "Each Bot’s Colour")
        case .blue: String(localized: "Blue")
        case .purple: String(localized: "Purple")
        case .pink: String(localized: "Pink")
        case .red: String(localized: "Red")
        case .orange: String(localized: "Orange")
        case .yellow: String(localized: "Yellow")
        case .green: String(localized: "Green")
        case .graphite: String(localized: "Graphite")
        }
    }

    func color(bot: Color) -> Color {
        switch self {
        case .accent: .accentColor
        case .bot: bot
        case .blue: .blue
        case .purple: .purple
        case .pink: .pink
        case .red: .red
        case .orange: .orange
        case .yellow: .yellow
        case .green: .green
        case .graphite: .gray
        }
    }

    /// Light bubbles (yellow) need dark text.
    var prefersDarkText: Bool { self == .yellow }
}

/// What sits behind the chat transcript.
public enum ChatBackground: String, CaseIterable, Identifiable, Sendable {
    case none, botTint, aurora, sunset, ocean, meadow, graphite, custom

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .none: String(localized: "None")
        case .botTint: String(localized: "Bot Colour")
        case .aurora: String(localized: "Aurora")
        case .sunset: String(localized: "Sunset")
        case .ocean: String(localized: "Ocean")
        case .meadow: String(localized: "Meadow")
        case .graphite: String(localized: "Graphite")
        case .custom: String(localized: "Custom Image")
        }
    }

    static var presets: [ChatBackground] { allCases.filter { $0 != .custom } }
}

@Observable
public final class AppearanceSettings {
    public var bubbleColor: BubbleColor { didSet { defaults.set(bubbleColor.rawValue, forKey: "bubbleColor") } }
    public var background: ChatBackground { didSet { defaults.set(background.rawValue, forKey: "chatBackground") } }
    /// 0 = full-strength background, 1 = almost hidden behind the window colour.
    public var backgroundDim: Double { didSet { defaults.set(backgroundDim, forKey: "chatBackgroundDim") } }
    /// Off by default, like web media: fetching anything a message names lets whoever wrote that
    /// message (or tricked the agent into writing it) send data out in the address.
    public var showLinkIcons: Bool { didSet { defaults.set(showLinkIcons, forKey: "showLinkIcons") } }
    /// Show images, videos and YouTube links from the web inline (fetched from those sites).
    public var loadWebMedia: Bool { didSet { defaults.set(loadWebMedia, forKey: "loadWebMedia") } }
    /// Run replies as server-side runs, so they finish even if you switch chats or quit Cohort.
    public var backgroundReplies: Bool { didSet { defaults.set(backgroundReplies, forKey: "backgroundReplies") } }
    /// Notifications and the Dock badge for messages in chats you aren't looking at.
    public var notifications: Bool { didSet { defaults.set(notifications, forKey: "notifications") } }
    /// Mask names, contact details, addresses, hostnames and keys, for taking screenshots.
    public var hidePersonalInfo: Bool { didSet { defaults.set(hidePersonalInfo, forKey: "hidePersonalInfo") } }
    public private(set) var customImage: NSImage?

    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private let directory: URL?

    init(defaults: UserDefaults, directory: URL?) {
        self.defaults = defaults
        self.directory = directory
        bubbleColor = BubbleColor(rawValue: defaults.string(forKey: "bubbleColor") ?? "") ?? .blue
        background = ChatBackground(rawValue: defaults.string(forKey: "chatBackground") ?? "") ?? .none
        backgroundDim = defaults.object(forKey: "chatBackgroundDim") as? Double ?? 0.35
        showLinkIcons = defaults.object(forKey: "showLinkIcons") as? Bool ?? false
        loadWebMedia = defaults.object(forKey: "loadWebMedia") as? Bool ?? false
        notifications = defaults.object(forKey: "notifications") as? Bool ?? true
        hidePersonalInfo = defaults.bool(forKey: "hidePersonalInfo")
        backgroundReplies = defaults.object(forKey: "backgroundReplies") as? Bool ?? true
        if let url = customImageURL { customImage = NSImage(contentsOf: url) }
        if background == .custom && customImage == nil { background = .none }
    }

    private var customImageURL: URL? { directory?.appending(path: "chat-background.png") }

    /// Copies the picked image into Application Support so it survives the sandbox grant ending.
    public func setCustomBackground(from url: URL) {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        guard let image = NSImage(contentsOf: url) else { NSSound.beep(); return }
        let scaled = image.fitting(maxSide: 2400)
        if let dest = customImageURL, let tiff = scaled.tiffRepresentation,
           let png = NSBitmapImageRep(data: tiff)?.representation(using: .png, properties: [:]) {
            try? FileManager.default.createDirectory(at: dest.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? png.write(to: dest)
        }
        customImage = scaled
        background = .custom
    }

    public func userBubble(bot: Color) -> Color { bubbleColor.color(bot: bot) }
    public var hasBackground: Bool { background != .none }
}

/// The chat backdrop. Like Messages, the default is the plain content colour: white in light
/// mode, near-black in dark. Wallpapers (as in WhatsApp) are pastel in light mode and deep,
/// low-saturation tones in dark mode, so bubbles and text stay crisp on either.
struct ChatBackdrop: View {
    let style: ChatBackground
    let image: NSImage?
    let tint: Color
    let dim: Double
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        ZStack {
            Color.chatBackground
            content.opacity(1 - dim * 0.8)
        }
        .accessibilityHidden(true)
    }

    @ViewBuilder private var content: some View {
        switch style {
        case .none: EmptyView()
        case .custom:
            if let image {
                Image(nsImage: image).resizable().scaledToFill()
                    .overlay(Color.black.opacity(scheme == .dark ? 0.35 : 0))
            }
        default:
            MeshGradient(width: 3, height: 3, points: [
                [0, 0], [0.5, 0], [1, 0],
                [0, 0.5], [0.62, 0.42], [1, 0.5],
                [0, 1], [0.5, 1], [1, 1],
            ], colors: colors.map(soften))
        }
    }

    /// Pastel over white in light mode; a deep tone over near-black in dark mode.
    private func soften(_ c: Color) -> Color {
        scheme == .dark ? c.mix(NSColor(white: 0.07, alpha: 1), 0.74) : c.mix(.white, 0.74)
    }

    private var colors: [Color] {
        switch style {
        case .botTint:
            let light = tint.mix(.white, 0.35), dark = tint.mix(.black, 0.25)
            return [light, tint, dark, tint, light, tint, dark, tint, light]
        case .aurora: return [.teal, .indigo, .purple, .cyan, .blue, .indigo, .mint, .teal, .purple]
        case .sunset: return [.orange, .pink, .purple, .yellow, .orange, .pink, .red, .pink, .purple]
        case .ocean: return [.cyan, .blue, .indigo, .teal, .cyan, .blue, .blue, .indigo, .cyan]
        case .meadow: return [.mint, .green, .yellow, .green, .mint, .teal, .yellow, .green, .mint]
        case .graphite: return [.gray, .secondary, .gray, .secondary, .gray, .secondary, .gray, .secondary, .gray]
        case .none, .custom: return Array(repeating: .clear, count: 9)
        }
    }
}

extension Color {
    /// Transcript background: white / near-black, like Messages.
    static let chatBackground = Color(nsColor: NSColor(name: "CohortChatBackground") { appearance in
        appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? NSColor(white: 0.105, alpha: 1) : .white
    })

    /// The agent's bubbles on the plain background (Messages' grey).
    static let receivedBubble = Color(nsColor: NSColor(name: "CohortReceivedBubble") { appearance in
        appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            ? NSColor(srgbRed: 0.22, green: 0.22, blue: 0.235, alpha: 1)
            : NSColor(srgbRed: 0.914, green: 0.914, blue: 0.922, alpha: 1)
    })

    /// The agent's bubbles over a wallpaper: solid, so text never sits on a busy picture.
    static let receivedBubbleOnWallpaper = Color(nsColor: NSColor(name: "CohortReceivedBubbleWallpaper") { appearance in
        appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            ? NSColor(srgbRed: 0.17, green: 0.175, blue: 0.19, alpha: 1)
            : .white
    })

    /// Blend toward another colour (0 = self, 1 = other), in sRGB.
    func mix(_ other: NSColor, _ fraction: CGFloat) -> Color {
        let base = NSColor(self).usingColorSpace(.sRGB) ?? NSColor(self)
        return Color(nsColor: base.blended(withFraction: fraction, of: other) ?? base)
    }

    /// CSS-style HSL (as Hermes defines profile colours) → SwiftUI colour.
    init(hue: Double, hslSaturation s: Double, lightness l: Double) {
        let v = l + s * min(l, 1 - l)
        let sv = v == 0 ? 0 : 2 * (1 - l / v)
        self.init(hue: hue, saturation: sv, brightness: v)
    }
}

extension NSImage {
    func fitting(maxSide: CGFloat) -> NSImage {
        let longest = max(size.width, size.height)
        guard longest > maxSide, longest > 0 else { return self }
        let scale = maxSide / longest
        let target = NSSize(width: size.width * scale, height: size.height * scale)
        let out = NSImage(size: target)
        out.lockFocus()
        draw(in: NSRect(origin: .zero, size: target), from: .zero, operation: .copy, fraction: 1)
        out.unlockFocus()
        return out
    }
}

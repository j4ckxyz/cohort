import AppKit
import SwiftUI

/// Each agent's face: the user's chosen picture, or a Liquid Glass mascot in the bot's Hermes
/// colour (the same colour the Hermes desktop app gives that profile). While the agent is working
/// the mascot glances around and blinks.
public struct AgentAvatar: View {
    let name: String
    let tint: Color
    let image: NSImage?
    var size: CGFloat = 32
    var working = false

    public init(agent: AgentState, size: CGFloat = 32, working: Bool = false) {
        self.name = agent.account.endpoint.profile ?? "default"
        self.tint = agent.tint
        self.image = agent.customAvatar
        self.size = size
        self.working = working
    }

    init(profile: String?, size: CGFloat, working: Bool = false) {
        self.name = profile ?? "default"
        self.tint = Self.hermesColor(profile: profile)
        self.image = nil
        self.size = size
        self.working = working
    }

    public var body: some View {
        Group {
            if let image {
                Image(nsImage: image).resizable().scaledToFill()
                    .frame(width: size, height: size)
                    .clipShape(.circle)
                    .overlay(alignment: .bottomTrailing) {
                        if working { WorkingBadge(tint: tint, size: size) }
                    }
            } else {
                GlassMascot(seed: Self.seed(name), tint: tint, size: size, working: working)
            }
        }
        .frame(width: size, height: size)
        .accessibilityHidden(true)
    }

    /// Hermes' own profile colour (apps/desktop `profileColor`): hue = Java-style string hash of the
    /// profile name mod 360 at HSL 68% / 58%; the primary `default` profile is violet #8b5cf6.
    /// A colour picked in Hermes (profile.yaml `ui_meta`) is only readable with a dashboard token.
    public static func hermesColor(profile: String?) -> Color {
        let key = (profile ?? "").trimmingCharacters(in: .whitespaces)
        if key.isEmpty || key == "default" {
            return Color(red: 0x8b / 255, green: 0x5c / 255, blue: 0xf6 / 255)
        }
        var hash: UInt32 = 0
        for unit in key.utf16 { hash = hash &* 31 &+ UInt32(unit) }
        return Color(hue: Double(hash % 360) / 360, hslSaturation: 0.68, lightness: 0.58)
    }

    /// Stable across launches (unlike `hashValue`).
    static func seed(_ s: String) -> UInt64 {
        var h: UInt64 = 0xcbf29ce484222325
        for b in s.lowercased().utf8 { h = (h ^ UInt64(b)) &* 0x100000001b3 }
        return h
    }
}

/// The bot's colour under real Liquid Glass (the system draws the rim light and edge refraction),
/// with two little eyes. Tinted glass turns grey in inactive windows, so the colour is its own
/// layer and the glass on top is clear.
private struct GlassMascot: View {
    let seed: UInt64
    let tint: Color
    let size: CGFloat
    let working: Bool

    var body: some View {
        TimelineView(.animation(minimumInterval: 1 / 30, paused: !working)) { context in
            let pose = working ? EyePose.at(context.date.timeIntervalSinceReferenceDate, seed: seed) : EyePose.rest(seed)
            Eyes(pose: pose, size: size)
        }
        .animation(.smooth(duration: 0.35), value: working)
        .frame(width: size, height: size)
        .background(Circle().fill(tint.gradient))
        .glassEffect(.clear.tint(tint.opacity(0.35)), in: .circle)
    }
}

/// Two white capsules. `pose` moves them together and squashes them for a blink.
private struct Eyes: View {
    let pose: EyePose
    let size: CGFloat

    var body: some View {
        let s = size
        HStack(spacing: s * 0.13) {
            eye
            eye
        }
        .shadow(color: .black.opacity(0.18), radius: s * 0.02, y: s * 0.01)
        .offset(x: s * pose.look.width, y: s * (0.02 + pose.look.height))
    }

    private var eye: some View {
        Capsule()
            .fill(.white)
            .frame(width: size * 0.1, height: size * 0.2 * max(0.12, 1 - pose.blink))
            .frame(height: size * 0.2)
    }
}

/// Where the eyes look (fractions of the avatar's size) and how closed they are (0…1).
struct EyePose: Equatable {
    var look: CGSize
    var blink: CGFloat

    static func rest(_ seed: UInt64) -> EyePose {
        EyePose(look: CGSize(width: CGFloat(Int((seed >> 8) % 5) - 2) * 0.015, height: 0), blink: 0)
    }

    /// A calm loop of glances with a blink every few seconds. Each agent starts at a different
    /// point in the loop so several busy bots don't move in lockstep.
    static func at(_ time: TimeInterval, seed: UInt64) -> EyePose {
        let t = time + Double(seed % 997) / 61
        // Glance targets, held for `hold` seconds each, easing between them.
        let stops: [CGSize] = [
            .init(width: 0, height: 0), .init(width: 0.07, height: -0.02), .init(width: 0.07, height: -0.02),
            .init(width: -0.06, height: 0.0), .init(width: -0.03, height: -0.05), .init(width: 0, height: 0),
            .init(width: 0.04, height: 0.03), .init(width: -0.07, height: -0.01),
        ]
        let hold = 0.85, move = 0.28
        let step = t / hold
        let i = Int(step) % stops.count
        let into = (step - floor(step)) * hold
        let from = stops[(i + stops.count - 1) % stops.count], to = stops[i]
        let p = min(1, into / move)
        let e = p * p * (3 - 2 * p)
        let look = CGSize(width: from.width + (to.width - from.width) * e,
                          height: from.height + (to.height - from.height) * e)
        // Blink: quick close and open, with a double blink every third time.
        let period = 3.4
        let cycle = Int(t / period)
        let inBlink = t - Double(cycle) * period
        let blinkLength = 0.16
        var blink: Double = 0
        if inBlink < blinkLength {
            blink = sin(.pi * inBlink / blinkLength)
        } else if cycle % 3 == 0, inBlink > 0.26, inBlink < 0.26 + blinkLength {
            blink = sin(.pi * (inBlink - 0.26) / blinkLength)
        }
        return EyePose(look: look, blink: CGFloat(blink))
    }
}

/// For agents with a custom picture: a small pulsing dot says "working".
private struct WorkingBadge: View {
    let tint: Color
    let size: CGFloat
    @State private var on = false

    var body: some View {
        Circle()
            .fill(tint)
            .frame(width: max(8, size * 0.26), height: max(8, size * 0.26))
            .overlay(Circle().strokeBorder(.background, lineWidth: 1.5))
            .scaleEffect(on ? 1 : 0.7)
            .opacity(on ? 1 : 0.6)
            .animation(.easeInOut(duration: 0.8).repeatForever(autoreverses: true), value: on)
            .onAppear { on = true }
    }
}

enum RelativeTime {
    /// Sidebar-style stamp: "7:34 PM", "Yesterday", "Tuesday", "11/2/26".
    static func short(_ date: Date?, now: Date = .now) -> String {
        guard let date else { return "" }
        let cal = Calendar.current
        if cal.isDateInToday(date) { return date.formatted(date: .omitted, time: .shortened) }
        if cal.isDateInYesterday(date) { return String(localized: "Yesterday") }
        if let days = cal.dateComponents([.day], from: cal.startOfDay(for: date), to: cal.startOfDay(for: now)).day, days < 7 {
            return date.formatted(.dateTime.weekday(.wide))
        }
        return date.formatted(date: .numeric, time: .omitted)
    }
}

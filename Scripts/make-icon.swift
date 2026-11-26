// Renders the Cohort app icon (all macOS sizes) into an .iconset, then iconutil makes the .icns.
//   swift Scripts/make-icon.swift <output.iconset>
import AppKit
import SwiftUI

extension Color {
    func mix(_ other: NSColor, _ f: CGFloat) -> Color {
        let base = NSColor(self).usingColorSpace(.sRGB)!
        return Color(nsColor: base.blended(withFraction: f, of: other)!)
    }
}

/// The same Liquid Glass bead as the in-app bot avatars (Sources/CohortUI/LiquidGlass.swift).
struct Blob: View {
    let tint: Color
    let size: CGFloat
    var body: some View {
        ZStack {
            Circle().fill(RadialGradient(colors: [tint.mix(.white, 0.3), tint, tint.mix(.black, 0.32)],
                                         center: UnitPoint(x: 0.32, y: 0.2), startRadius: 0, endRadius: size * 0.95))
            Ellipse().fill(tint.mix(.white, 0.55).opacity(0.75))
                .frame(width: size * 0.7, height: size * 0.3).offset(y: size * 0.37).blur(radius: size * 0.08)
            HStack(spacing: size * 0.13) {
                Capsule().fill(.white).frame(width: size * 0.1, height: size * 0.2)
                Capsule().fill(.white).frame(width: size * 0.1, height: size * 0.2)
            }
            .shadow(color: tint.mix(.black, 0.5).opacity(0.45), radius: size * 0.02, y: size * 0.01)
            .offset(y: size * 0.02)
            Ellipse().fill(LinearGradient(colors: [.white.opacity(0.62), .white.opacity(0.03)], startPoint: .top, endPoint: .bottom))
                .frame(width: size * 0.7, height: size * 0.38).offset(y: -size * 0.27).blur(radius: size * 0.012)
            Circle().strokeBorder(LinearGradient(colors: [.white.opacity(0.9), .white.opacity(0.08), .white.opacity(0.45)],
                                                 startPoint: .topLeading, endPoint: .bottomTrailing), lineWidth: size * 0.03)
        }
        .frame(width: size, height: size)
        .clipShape(Circle())
        .compositingGroup()
        .shadow(color: tint.mix(.black, 0.45).opacity(0.5), radius: size * 0.07, y: size * 0.04)
    }
}

struct Icon: View {
    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 185, style: .continuous)
        ZStack {
            // macOS 26 grid: 824pt body on a 1024 canvas, continuous corners, glass-edged plate.
            shape.fill(LinearGradient(colors: [Color(red: 0.2, green: 0.19, blue: 0.32), Color(red: 0.06, green: 0.06, blue: 0.11)],
                                      startPoint: .top, endPoint: .bottom))
                .overlay {
                    // Soft light falling across the top of the plate.
                    Ellipse().fill(RadialGradient(colors: [.white.opacity(0.16), .clear], center: .center, startRadius: 0, endRadius: 420))
                        .frame(width: 900, height: 520).offset(y: -300).blur(radius: 60)
                }
                .overlay(shape.strokeBorder(LinearGradient(colors: [.white.opacity(0.55), .white.opacity(0.06), .white.opacity(0.22)],
                                                           startPoint: .topLeading, endPoint: .bottomTrailing), lineWidth: 6))
                .clipShape(shape)
                .frame(width: 824, height: 824)
                .shadow(color: .black.opacity(0.3), radius: 20, y: 12)
            Blob(tint: Color(red: 0.25, green: 0.82, blue: 0.58), size: 250).offset(x: 170, y: 95)
            Blob(tint: Color(red: 0.25, green: 0.55, blue: 1.0), size: 250).offset(x: -170, y: 95)
            Blob(tint: Color(red: 0x8b / 255, green: 0x5c / 255, blue: 0xf6 / 255), size: 340).offset(y: -60)
        }
        .frame(width: 1024, height: 1024)
    }
}

let out = URL(fileURLWithPath: CommandLine.arguments[1])
try? FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
MainActor.assumeIsolated {
    let renderer = ImageRenderer(content: Icon())
    renderer.scale = 1
    guard let master = renderer.cgImage else { fatalError("render failed") }
    for (points, scales) in [(16, [1, 2]), (32, [1, 2]), (128, [1, 2]), (256, [1, 2]), (512, [1, 2])] {
        for scale in scales {
            let px = points * scale
            let ctx = CGContext(data: nil, width: px, height: px, bitsPerComponent: 8, bytesPerRow: 0,
                                space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
            ctx.interpolationQuality = .high
            ctx.draw(master, in: CGRect(x: 0, y: 0, width: px, height: px))
            let name = "icon_\(points)x\(points)\(scale == 2 ? "@2x" : "").png"
            try! NSBitmapImageRep(cgImage: ctx.makeImage()!).representation(using: .png, properties: [:])!
                .write(to: out.appending(path: name))
        }
    }
}
print("wrote \(out.path)")

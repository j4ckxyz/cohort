// Put a real window capture (screencapture -l, which keeps the window's own corners and shadow)
// on a soft backdrop for the README. The window is drawn as captured: no masking or extra shadow.
//
//   swift Scripts/frame-screenshot.swift in.png out.png [light|dark] [width]
import AppKit

let args = CommandLine.arguments
guard args.count >= 3, let source = NSImage(contentsOfFile: args[1]),
      let cg = source.cgImage(forProposedRect: nil, context: nil, hints: nil) else {
    print("usage: frame-screenshot.swift in.png out.png [light|dark] [width]"); exit(1)
}
let dark = args.count > 3 && args[3] == "dark"
let targetWidth = args.count > 4 ? CGFloat(Double(args[4]) ?? 0) : 0

// The capture already carries the window shadow as transparent margins; add a little more room.
let w = CGFloat(cg.width), h = CGFloat(cg.height)
let pad = (w * 0.04).rounded()
var size = CGSize(width: w + pad * 2, height: h + pad * 2)
let scale = targetWidth > 0 ? min(1, targetWidth / size.width) : 1
size = CGSize(width: (size.width * scale).rounded(), height: (size.height * scale).rounded())

let ctx = CGContext(data: nil, width: Int(size.width), height: Int(size.height), bitsPerComponent: 8, bytesPerRow: 0,
                    space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
ctx.interpolationQuality = .high

// Backdrop: a soft diagonal gradient, like a desktop.
let colors: [CGColor] = dark
    ? [CGColor(srgbRed: 0.16, green: 0.12, blue: 0.32, alpha: 1), CGColor(srgbRed: 0.05, green: 0.17, blue: 0.27, alpha: 1)]
    : [CGColor(srgbRed: 0.80, green: 0.85, blue: 1.00, alpha: 1), CGColor(srgbRed: 0.96, green: 0.84, blue: 0.93, alpha: 1)]
let gradient = CGGradient(colorsSpace: CGColorSpace(name: CGColorSpace.sRGB), colors: colors as CFArray, locations: [0, 1])!
ctx.drawLinearGradient(gradient, start: CGPoint(x: 0, y: size.height), end: CGPoint(x: size.width, y: 0), options: [])

ctx.draw(cg, in: CGRect(x: pad * scale, y: pad * scale, width: w * scale, height: h * scale))

let out = NSBitmapImageRep(cgImage: ctx.makeImage()!)
try! out.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: args[2]))
print("✓ \(args[2]) \(Int(size.width))×\(Int(size.height))")

// Put a window screenshot on a backdrop with rounded corners and a window shadow, for the README.
//
//   swift Scripts/frame-screenshot.swift in.png out.png [light|dark]
import AppKit

let args = CommandLine.arguments
guard args.count >= 3, let source = NSImage(contentsOfFile: args[1]),
      let cg = source.cgImage(forProposedRect: nil, context: nil, hints: nil) else {
    print("usage: frame-screenshot.swift in.png out.png [light|dark]"); exit(1)
}
let dark = args.count > 3 && args[3] == "dark"

let w = CGFloat(cg.width), h = CGFloat(cg.height)
let pad = (w * 0.075).rounded()
let size = CGSize(width: w + pad * 2, height: h + pad * 2)
let radius = (w / 1180 * 26).rounded()   // macOS 26 window corners, scaled to the capture

let ctx = CGContext(data: nil, width: Int(size.width), height: Int(size.height), bitsPerComponent: 8, bytesPerRow: 0,
                    space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!

// Backdrop: a soft diagonal gradient, like a desktop.
let colors: [CGColor] = dark
    ? [CGColor(srgbRed: 0.16, green: 0.12, blue: 0.32, alpha: 1), CGColor(srgbRed: 0.05, green: 0.17, blue: 0.27, alpha: 1)]
    : [CGColor(srgbRed: 0.80, green: 0.85, blue: 1.00, alpha: 1), CGColor(srgbRed: 0.96, green: 0.84, blue: 0.93, alpha: 1)]
let gradient = CGGradient(colorsSpace: CGColorSpace(name: CGColorSpace.sRGB), colors: colors as CFArray, locations: [0, 1])!
ctx.drawLinearGradient(gradient, start: CGPoint(x: 0, y: size.height), end: CGPoint(x: size.width, y: 0), options: [])

let frame = CGRect(x: pad, y: pad, width: w, height: h)
let shape = CGPath(roundedRect: frame, cornerWidth: radius, cornerHeight: radius, transform: nil)

// Window shadow: a wide soft one and a tight contact one.
for (blur, alpha, offset) in [(w * 0.045, 0.38, w * 0.014), (w * 0.006, 0.25, w * 0.002)] {
    ctx.saveGState()
    ctx.setShadow(offset: CGSize(width: 0, height: -offset), blur: blur, color: CGColor(gray: 0, alpha: alpha))
    ctx.addPath(shape)
    ctx.setFillColor(CGColor(gray: dark ? 0.12 : 1, alpha: 1))
    ctx.fillPath()
    ctx.restoreGState()
}

ctx.saveGState()
ctx.addPath(shape)
ctx.clip()
ctx.draw(cg, in: frame)
ctx.restoreGState()

// Hairline edge, as macOS draws around windows.
ctx.addPath(shape)
ctx.setStrokeColor(CGColor(gray: dark ? 1 : 0, alpha: dark ? 0.22 : 0.18))
ctx.setLineWidth(max(1, w / 1180))
ctx.strokePath()

let out = NSBitmapImageRep(cgImage: ctx.makeImage()!)
try! out.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: args[2]))
print("✓ \(args[2]) \(Int(size.width))×\(Int(size.height))")

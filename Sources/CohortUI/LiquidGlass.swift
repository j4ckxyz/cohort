import SwiftUI

/// The one look every coloured icon in Cohort shares: the colour as its own softly lit layer,
/// under real Liquid Glass (`glassEffect`), which draws the system's rim light and edge
/// refraction. The glass is clear rather than tinted because tinted glass greys out whenever the
/// window is inactive, and an icon's colour is part of what it means.
struct GlassIconStyle<S: InsettableShape>: ViewModifier {
    let tint: Color
    let shape: S
    let size: CGFloat
    var shadow = true

    func body(content: Content) -> some View {
        content
            .frame(width: size, height: size)
            .background(shape.fill(tint.gradient))
            .glassEffect(.clear.tint(tint.opacity(0.35)), in: shape)
    }
}

extension View {
    /// Liquid-glass icon treatment in `tint`, sized `size`×`size`.
    func glassIcon<S: InsettableShape>(_ tint: Color, in shape: S, size: CGFloat, shadow: Bool = true) -> some View {
        modifier(GlassIconStyle(tint: tint, shape: shape, size: size, shadow: shadow))
    }
}

/// A white SF Symbol on a glass circle or squircle.
struct GlassSymbol: View {
    let systemName: String
    let tint: Color
    var size: CGFloat = 22
    var squircle = false
    var glyphScale: CGFloat?

    var body: some View {
        let glyph = Image(systemName: systemName)
            .font(.system(size: size * (glyphScale ?? (squircle ? 0.52 : 0.46)), weight: .semibold))
            .foregroundStyle(.white)
            .shadow(color: .black.opacity(0.2), radius: size * 0.02, y: size * 0.015)
        Group {
            if squircle {
                glyph.glassIcon(tint, in: RoundedRectangle(cornerRadius: size * 0.26, style: .continuous), size: size)
            } else {
                glyph.glassIcon(tint, in: Circle(), size: size)
            }
        }
        .accessibilityHidden(true)
    }
}

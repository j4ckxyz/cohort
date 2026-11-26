import SwiftUI

/// Side-by-side Liquid Glass treatments for the mascot (design exploration only).
struct AvatarLab: View {
    let tints: [Color] = [Color(red: 0x8b / 255, green: 0x5c / 255, blue: 0xf6 / 255), .blue, .green, .orange]

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            row("A current-ish gradient") { t, s in AnyView(gradient(t, s)) }
            row("B glass .regular.tint") { t, s in AnyView(eyes(s).frame(width: s, height: s).glassEffect(.regular.tint(t), in: .circle)) }
            row("C fill + glass .clear") { t, s in
                AnyView(eyes(s).frame(width: s, height: s)
                    .background(Circle().fill(t.gradient))
                    .glassEffect(.clear.tint(t.opacity(0.35)), in: .circle))
            }
            row("D glass .regular.tint 0.85 + inner light") { t, s in
                AnyView(ZStack {
                    Circle().fill(RadialGradient(colors: [.white.opacity(0.28), .clear], center: .init(x: 0.5, y: 0.15), startRadius: 0, endRadius: s * 0.6))
                    eyes(s)
                }.frame(width: s, height: s).glassEffect(.regular.tint(t.opacity(0.85)), in: .circle))
            }
            row("E fill gradient + glass .regular.tint") { t, s in
                AnyView(eyes(s).frame(width: s, height: s)
                    .background(Circle().fill(LinearGradient(colors: [t.mix(with: .white, by: 0.15), t.mix(with: .black, by: 0.2)], startPoint: .top, endPoint: .bottom)))
                    .glassEffect(.regular.tint(t.opacity(0.5)), in: .circle))
            }
        }
        .padding(24)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(.background)
    }

    func row(_ label: String, _ make: @escaping (Color, CGFloat) -> AnyView) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(label).font(.caption).foregroundStyle(.secondary)
            HStack(spacing: 26) {
                ForEach(Array(tints.enumerated()), id: \.offset) { _, t in
                    HStack(spacing: 14) { make(t, 56); make(t, 36); make(t, 24) }
                }
            }
            HStack(spacing: 26) {
                ForEach(Array(tints.enumerated()), id: \.offset) { _, t in
                    HStack(spacing: 14) { make(t, 56); make(t, 36); make(t, 24) }
                }
            }
            .padding(10)
            .background(.regularMaterial, in: .rect(cornerRadius: 12))
        }
    }

    func eyes(_ s: CGFloat) -> some View {
        HStack(spacing: s * 0.13) {
            Capsule().fill(.white).frame(width: s * 0.1, height: s * 0.2)
            Capsule().fill(.white).frame(width: s * 0.1, height: s * 0.2)
        }
        .shadow(color: .black.opacity(0.18), radius: s * 0.02, y: s * 0.01)
    }

    func gradient(_ t: Color, _ s: CGFloat) -> some View {
        eyes(s).frame(width: s, height: s).background(Circle().fill(RadialGradient(
            colors: [t.mix(with: .white, by: 0.3), t, t.mix(with: .black, by: 0.32)],
            center: UnitPoint(x: 0.32, y: 0.2), startRadius: 0, endRadius: s * 0.95)))
    }
}

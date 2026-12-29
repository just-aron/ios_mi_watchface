import SwiftUI

// MARK: - Ambient Canvas for Liquid Glass Refraction

struct LiquidGlassBackground: View {
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        ZStack {
            LinearGradient(
                colors: colorScheme == .dark
                    ? [
                        Color(red: 0.04, green: 0.06, blue: 0.12),
                        Color(red: 0.06, green: 0.05, blue: 0.14),
                        Color(red: 0.03, green: 0.09, blue: 0.14)
                    ]
                    : [
                        Color(red: 0.92, green: 0.95, blue: 1.00),
                        Color(red: 0.95, green: 0.93, blue: 0.99),
                        Color(red: 0.90, green: 0.97, blue: 0.98)
                    ],
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            )

            Circle()
                .fill(Color.cyan.opacity(colorScheme == .dark ? 0.18 : 0.22))
                .frame(width: 280, height: 280)
                .blur(radius: 80)
                .offset(x: -120, y: -260)

            Circle()
                .fill(Color.indigo.opacity(colorScheme == .dark ? 0.22 : 0.16))
                .frame(width: 320, height: 320)
                .blur(radius: 90)
                .offset(x: 130, y: -120)

            Circle()
                .fill(Color.mint.opacity(colorScheme == .dark ? 0.12 : 0.16))
                .frame(width: 260, height: 260)
                .blur(radius: 85)
                .offset(x: -80, y: 300)
        }
        .ignoresSafeArea()
    }
}

// MARK: - Native iOS 26/27 Liquid Glass Card Modifier

struct LiquidGlassCardModifier: ViewModifier {
    var cornerRadius: CGFloat = 24
    var padding: CGFloat = 16
    var alignment: Alignment = .leading
    @Environment(\.colorScheme) private var colorScheme

    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        let padded = content.padding(padding)

        #if compiler(>=6.2)
        if #available(iOS 26.0, *) {
            padded
                .frame(maxWidth: .infinity, alignment: alignment)
                .glassEffect(.regular, in: shape)
        } else {
            fallbackCard(padded, shape: shape)
        }
        #else
        fallbackCard(padded, shape: shape)
        #endif
    }

    private func fallbackCard(_ content: some View, shape: RoundedRectangle) -> some View {
        content
            .frame(maxWidth: .infinity, alignment: alignment)
            .background(.ultraThinMaterial, in: shape)
            .overlay(
                shape.strokeBorder(
                    LinearGradient(
                        colors: [
                            Color.white.opacity(colorScheme == .dark ? 0.28 : 0.72),
                            Color.white.opacity(colorScheme == .dark ? 0.06 : 0.18),
                            Color.white.opacity(colorScheme == .dark ? 0.14 : 0.35)
                        ],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    ),
                    lineWidth: 1
                )
            )
            .shadow(
                color: Color.black.opacity(colorScheme == .dark ? 0.32 : 0.08),
                radius: 16,
                x: 0,
                y: 8
            )
    }
}

// MARK: - Native Liquid Glass Button Modifier

struct LiquidGlassButtonModifier: ViewModifier {
    var prominent: Bool = false

    func body(content: Content) -> some View {
        #if compiler(>=6.2)
        if #available(iOS 26.0, *) {
            if prominent {
                content.buttonStyle(.glassProminent)
            } else {
                content.buttonStyle(.glass)
            }
        } else {
            fallbackButton(content)
        }
        #else
        fallbackButton(content)
        #endif
    }

    @ViewBuilder
    private func fallbackButton(_ content: Content) -> some View {
        if prominent {
            content
                .buttonStyle(.borderedProminent)
                .buttonBorderShape(.capsule)
        } else {
            content
                .buttonStyle(.bordered)
                .buttonBorderShape(.capsule)
        }
    }
}

// MARK: - Glass Status Pill

struct GlassStatusPill: View {
    let text: String
    let color: Color

    var body: some View {
        Text(text)
            .font(.caption.weight(.semibold))
            .padding(.horizontal, 10)
            .padding(.vertical, 5)
            .background(color.opacity(0.16), in: Capsule())
            .overlay(
                Capsule()
                    .strokeBorder(color.opacity(0.35), lineWidth: 0.75)
            )
            .foregroundColor(color)
    }
}

extension View {
    func liquidGlassCard(
        cornerRadius: CGFloat = 24,
        padding: CGFloat = 16,
        alignment: Alignment = .leading
    ) -> some View {
        modifier(LiquidGlassCardModifier(cornerRadius: cornerRadius, padding: padding, alignment: alignment))
    }

    func liquidGlassButton(prominent: Bool = false) -> some View {
        modifier(LiquidGlassButtonModifier(prominent: prominent))
    }
}

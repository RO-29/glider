import AppKit
import SwiftUI

public enum GliderPalette {
    public static let cyan = Color(hex: "#0EA5E9")
    public static let cyanBright = Color(hex: "#38BDF8")
    public static let emerald = Color(hex: "#10B981")
    public static let amber = Color(hex: "#F59E0B")
    public static let coral = Color(hex: "#EF4444")
    public static let orange = Color(hex: "#FB923C")
    public static let violet = Color(hex: "#8B5CF6")

    public static func subtleFill(for colorScheme: ColorScheme) -> Color {
        Color.primary.opacity(colorScheme == .dark ? 0.12 : 0.08)
    }

    public static func hairlineStroke(for colorScheme: ColorScheme) -> Color {
        colorScheme == .dark ? Color.white.opacity(0.18) : Color.black.opacity(0.11)
    }
}

public struct GliderGlassSurface<S: InsettableShape>: ViewModifier {
    public let shape: S
    public let accentColor: Color?
    public let accentLineWidth: CGFloat
    public let shadowRadius: CGFloat
    public let shadowY: CGFloat

    @Environment(\.colorScheme) private var colorScheme

    public init(
        shape: S,
        accentColor: Color? = nil,
        accentLineWidth: CGFloat = 1.0,
        shadowRadius: CGFloat = 14,
        shadowY: CGFloat = 6
    ) {
        self.shape = shape
        self.accentColor = accentColor
        self.accentLineWidth = accentLineWidth
        self.shadowRadius = shadowRadius
        self.shadowY = shadowY
    }

    public func body(content: Content) -> some View {
        let baseStroke = GliderPalette.hairlineStroke(for: colorScheme)
        let strokeColor = accentColor?.opacity(colorScheme == .dark ? 0.62 : 0.48) ?? baseStroke
        let shadowColor = Color.black.opacity(colorScheme == .dark ? 0.36 : 0.16)

        if #available(macOS 26.0, *) {
            content
                .glassEffect(.regular, in: shape)
                .overlay(shape.strokeBorder(strokeColor, lineWidth: accentLineWidth))
                .shadow(color: shadowColor, radius: shadowRadius, y: shadowY)
        } else {
            content
                .background(
                    shape
                        .fill(.ultraThinMaterial)
                        .overlay(
                            shape.fill(colorScheme == .dark ? Color.black.opacity(0.24) : Color.white.opacity(0.36))
                        )
                        .overlay(shape.strokeBorder(strokeColor, lineWidth: accentLineWidth))
                )
                .shadow(color: shadowColor, radius: shadowRadius, y: shadowY)
        }
    }
}

// Subtle horizontal shimmer across status text while thinking; disabled under Reduce Motion.
public struct GliderShimmerModifier: ViewModifier {
    public let active: Bool

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var phase: CGFloat = -0.8

    public init(active: Bool) {
        self.active = active
    }

    public func body(content: Content) -> some View {
        if active && !reduceMotion {
            content
                .overlay(
                    GeometryReader { geo in
                        let w = max(1, geo.size.width)
                        LinearGradient(
                            stops: [
                                .init(color: .clear, location: 0.0),
                                .init(color: Color.primary.opacity(0.55), location: 0.5),
                                .init(color: .clear, location: 1.0)
                            ],
                            startPoint: .leading,
                            endPoint: .trailing
                        )
                        .frame(width: w * 0.55)
                        .offset(x: phase * w)
                    }
                    .allowsHitTesting(false)
                    .mask(content)
                )
                .onAppear {
                    phase = -0.7
                    withAnimation(.linear(duration: 1.35).repeatForever(autoreverses: false)) {
                        phase = 1.3
                    }
                }
        } else {
            content
        }
    }
}

public extension View {
    func gliderGlassSurface(
        cornerRadius: CGFloat = 14,
        accentColor: Color? = nil,
        accentLineWidth: CGFloat = 1.0,
        shadowRadius: CGFloat = 14,
        shadowY: CGFloat = 6
    ) -> some View {
        modifier(
            GliderGlassSurface(
                shape: RoundedRectangle(cornerRadius: cornerRadius, style: .continuous),
                accentColor: accentColor,
                accentLineWidth: accentLineWidth,
                shadowRadius: shadowRadius,
                shadowY: shadowY
            )
        )
    }

    func gliderGlassCapsule(
        accentColor: Color? = nil,
        accentLineWidth: CGFloat = 1.0,
        shadowRadius: CGFloat = 14,
        shadowY: CGFloat = 6
    ) -> some View {
        modifier(
            GliderGlassSurface(
                shape: Capsule(style: .continuous),
                accentColor: accentColor,
                accentLineWidth: accentLineWidth,
                shadowRadius: shadowRadius,
                shadowY: shadowY
            )
        )
    }

    func gliderShimmer(active: Bool) -> some View {
        modifier(GliderShimmerModifier(active: active))
    }
}

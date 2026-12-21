import DiskerCore
import SwiftUI

extension StorageCategory {
    /// Fixed sRGB components from the design mock. Keeping the raw components lets us
    /// precompute lifted/faded gradient stops once at startup without calling into `NSColor`
    /// color-space conversion on every sunburst frame.
    private var sRGB: (r: Double, g: Double, b: Double) {
        switch self {
        case .users: return (0.29, 0.58, 0.99)
        case .applications: return (0.65, 0.45, 0.98)
        case .documents: return (0.97, 0.40, 0.55)
        case .media: return (1.00, 0.62, 0.26)
        case .pictures: return (0.88, 0.82, 0.30)
        case .developer: return (0.22, 0.82, 0.78)
        case .system: return (0.32, 0.83, 0.52)
        case .other: return (0.66, 0.70, 0.76)
        }
    }

    /// Palette from the design mock. Hue carries the meaning, so these are fixed rather than
    /// derived from the system accent — a chart whose colours shift with a user preference
    /// would break its own legend.
    var color: Color {
        Self.cachedColors[self] ?? Color(red: 0.66, green: 0.70, blue: 0.76)
    }

    /// Precomputed radial gradient for a wedge at `ring`, avoiding per-frame `NSColor`
    /// conversion and `Gradient` construction during Canvas draws.
    func ringGradient(ring: Int, highlighted: Bool) -> Gradient {
        let clampedRing = max(0, min(ring, Self.maxPrecomputedRing))
        let table = highlighted ? Self.highlightedGradients : Self.normalGradients
        if let gradients = table[self] {
            return gradients[clampedRing]
        }
        return Self.makeGradient(for: self, ring: clampedRing, highlighted: highlighted)
    }

    private static let maxPrecomputedRing = 7

    private static let cachedColors: [StorageCategory: Color] = {
        Dictionary(uniqueKeysWithValues: StorageCategory.allCases.map { category in
            let c = category.sRGB
            return (category, Color(red: c.r, green: c.g, blue: c.b))
        })
    }()

    private static let normalGradients: [StorageCategory: [Gradient]] = {
        Dictionary(uniqueKeysWithValues: StorageCategory.allCases.map { category in
            let rings = (0...maxPrecomputedRing).map {
                makeGradient(for: category, ring: $0, highlighted: false)
            }
            return (category, rings)
        })
    }()

    private static let highlightedGradients: [StorageCategory: [Gradient]] = {
        Dictionary(uniqueKeysWithValues: StorageCategory.allCases.map { category in
            let rings = (0...maxPrecomputedRing).map {
                makeGradient(for: category, ring: $0, highlighted: true)
            }
            return (category, rings)
        })
    }()

    private static func makeGradient(
        for category: StorageCategory, ring: Int, highlighted: Bool
    ) -> Gradient {
        let c = category.sRGB
        let lift = 0.22
        let lifted = Color(
            red: c.r * (1 - lift) + lift,
            green: c.g * (1 - lift) + lift,
            blue: c.b * (1 - lift) + lift
        )
        let baseColor = Color(red: c.r, green: c.g, blue: c.b)
        let depthFade = 0.16 * Double(ring)
        return Gradient(colors: [
            lifted.opacity(highlighted ? 1.0 : 0.92 - depthFade * 0.3),
            baseColor.opacity(highlighted ? 1.0 : 0.88 - depthFade * 0.3),
        ])
    }
}

extension Color {
    /// Blends toward another colour. Used to lift the inner edge of a chart band so the
    /// ring reads as a curved surface rather than a flat annulus.
    func mixed(with other: Color, amount: Double) -> Color {
        let clamped = max(0, min(1, amount))
        let base = NSColor(self).usingColorSpace(.sRGB) ?? .white
        let target = NSColor(other).usingColorSpace(.sRGB) ?? .white
        return Color(
            red: Double(base.redComponent) * (1 - clamped) + Double(target.redComponent) * clamped,
            green: Double(base.greenComponent) * (1 - clamped)
                + Double(target.greenComponent) * clamped,
            blue: Double(base.blueComponent) * (1 - clamped)
                + Double(target.blueComponent) * clamped)
    }
}

/// The app's only custom Liquid Glass.
///
/// Liquid Glass is a *functional layer* that floats above content — toolbars, sidebars,
/// navigation. Apple's rule is that it does not belong in the content layer, and everything
/// the system already draws in glass (toolbar, sidebar, inspector, sheets) is left alone to
/// do so. What remains for us is the one genuine case this app has: the controls that float
/// over the sunburst canvas.
///
/// The material produces its own lensing, specular edge, adaptive shadow and tone-mapped
/// tint. So this modifier deliberately draws *nothing*: no rim stroke, no drop shadow, no
/// gradient, no white "lift" tint. An earlier version added all four, which is what made the
/// panels read as frosted cards rather than as glass — a hand-drawn hairline and a static
/// shadow are exactly the vocabulary the real material replaces.
///
/// It also never wraps the effect in an opacity or a compositing group, and never puts a fill
/// behind it. Each of those flattens the layer the material samples, and refraction is the
/// whole point.
struct FloatingGlass<S: Shape>: ViewModifier {
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    var shape: S
    /// Only ever set on the hub. Tint is adaptive tone mapping rather than a colour wash, and
    /// Apple's warning holds: when everything is tinted, nothing stands out.
    var tint: Color?
    var interactive: Bool

    private var glass: Glass {
        // `identity` is the documented no-op, so the accessible path keeps the same view tree
        // and the same view identity — which matters here because these shapes morph.
        guard !reduceTransparency else { return .identity }
        let base = tint.map { Glass.regular.tint($0) } ?? .regular
        return interactive ? base.interactive() : base
    }

    func body(content: Content) -> some View {
        content
            .glassEffect(glass, in: shape)
            // Only ever non-clear when the glass above is `identity`, so this is a fallback
            // surface rather than a fill sitting behind live glass.
            .background(
                reduceTransparency ? AnyShapeStyle(.background) : AnyShapeStyle(.clear),
                in: shape)
    }
}

extension View {
    /// Floats this view above the content layer on Liquid Glass.
    ///
    /// Apply last: SwiftUI anchors the glass to the view's bounds, so padding and any modifier
    /// that changes appearance must already have been applied.
    ///
    /// Uses the `regular` variant throughout. `clear` is non-adaptive and would need its own
    /// dimming layer; every floating element here carries dense figures over a chart whose
    /// colours vary from pale to saturated, which is precisely the case Apple reserves
    /// `regular` for. The two variants are never mixed.
    func floatingGlass(
        in shape: some Shape = Capsule(),
        tint: Color? = nil,
        interactive: Bool = false
    ) -> some View {
        modifier(FloatingGlass(shape: shape, tint: tint, interactive: interactive))
    }
}

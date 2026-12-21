import DiskerCore
import SwiftUI

// The pieces every Clean Up step shares, so Start, Preview, Review, Run and Done read as one
// workspace.
//
// Two layers, kept apart the way AGENTS.md describes. The content layer (cards, the
// category list, the size bar) uses standard fills and never glass. The functional layer
// (the tool switcher at the top and the action bar at the bottom) floats above it on Liquid
// Glass, with the scroll edge effect between them so content running underneath stays out of
// the way of the controls.

// MARK: - Category look

/// How a Mole section looks: an SF Symbol and one of the colours the chart already uses, so a
/// cache category and the chart wedge it lives in share a hue.
enum CleanUpSectionStyle {
    struct Look {
        let symbol: String
        let color: Color
    }

    static func look(for section: String) -> Look {
        switch section.lowercased() {
        case "user essentials": return Look(symbol: "person.fill", color: StorageCategory.users.color)
        case "app caches": return Look(symbol: "square.stack.3d.up.fill", color: StorageCategory.applications.color)
        case "application support": return Look(symbol: "folder.fill", color: StorageCategory.applications.color)
        case "apps & utilities": return Look(symbol: "wrench.and.screwdriver.fill", color: StorageCategory.media.color)
        case "browsers": return Look(symbol: "globe", color: StorageCategory.documents.color)
        case "cloud & office": return Look(symbol: "icloud.fill", color: StorageCategory.pictures.color)
        case "developer tools", "project artifacts": return Look(symbol: "hammer.fill", color: StorageCategory.developer.color)
        case "virtualization": return Look(symbol: "server.rack", color: StorageCategory.developer.color)
        case "system": return Look(symbol: "gearshape.fill", color: StorageCategory.system.color)
        case "apple silicon updates": return Look(symbol: "cpu.fill", color: StorageCategory.system.color)
        case "time machine": return Look(symbol: "clock.arrow.trianglehead.counterclockwise.rotate.90", color: StorageCategory.system.color)
        case "device backups & firmware": return Look(symbol: "iphone", color: StorageCategory.media.color)
        case "large files": return Look(symbol: "doc.fill", color: StorageCategory.media.color)
        case "app leftovers": return Look(symbol: "archivebox.fill", color: StorageCategory.other.color)
        case "external volume": return Look(symbol: "externaldrive.fill", color: StorageCategory.other.color)
        case "not removed": return Look(symbol: "hand.raised.fill", color: StorageCategory.other.color)
        default:
            if section.lowercased().contains("removed") {
                return Look(symbol: "trash.fill", color: StorageCategory.documents.color)
            }
            if section.lowercased().contains("kept") {
                return Look(symbol: "lock.fill", color: StorageCategory.system.color)
            }
            return Look(symbol: "folder.fill", color: StorageCategory.other.color)
        }
    }

    /// The tool's own look, for the Start step's badge.
    static func look(for operation: MoleOperation) -> Look {
        switch operation {
        case .clean: return Look(symbol: "sparkles", color: StorageCategory.users.color)
        case .purge: return Look(symbol: "hammer.fill", color: StorageCategory.developer.color)
        case .uninstall: return Look(symbol: "xmark.app.fill", color: StorageCategory.applications.color)
        case .installer: return Look(symbol: "shippingbox.fill", color: StorageCategory.media.color)
        case .optimize: return Look(symbol: "gauge.with.dots.needle.67percent", color: StorageCategory.system.color)
        }
    }
}

/// A rounded square in a category colour with a white symbol, the way System Settings marks
/// its panes. Content layer: a plain fill, never glass.
struct CategoryBadge: View {
    let look: CleanUpSectionStyle.Look
    var size: CGFloat = 24

    var body: some View {
        RoundedRectangle(cornerRadius: size * 0.26, style: .continuous)
            .fill(look.color)
            .frame(width: size, height: size)
            .overlay {
                Image(systemName: look.symbol)
                    .font(.system(size: size * 0.5, weight: .semibold))
                    .foregroundStyle(.white)
            }
            .accessibilityHidden(true)
    }
}

// MARK: - Content cards

/// A grouped box on the content layer, the System Settings way: a standard quaternary fill,
/// no border, no shadow.
struct CleanUpCard<Content: View>: View {
    @Environment(\.colorSchemeContrast) private var contrast
    @ViewBuilder var content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: 0) { content }
            .padding(16)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(.fill.quaternary, in: .rect(cornerRadius: 14, style: .continuous))
            .overlay {
                // Increase Contrast only: a quaternary fill alone can vanish against the
                // window background for the people who asked for stronger edges.
                if contrast == .increased {
                    RoundedRectangle(cornerRadius: 14, style: .continuous)
                        .strokeBorder(.secondary, lineWidth: 1)
                }
            }
    }
}

/// One segment of the size bar.
struct SizeSegment: Identifiable {
    let id: String
    let title: String
    let bytes: UInt64
    let color: Color
}

/// Storage-style bar: one coloured run per category, sized by bytes, over a track for the
/// rest. With a legend underneath, so the colours are never the only carrier of meaning.
struct SizeBreakdownBar: View {
    let segments: [SizeSegment]
    var showsLegend = true

    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var total: UInt64 { segments.reduce(0) { $0 &+ $1.bytes } }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            GeometryReader { proxy in
                let visible = segments.filter { $0.bytes > 0 }
                let gaps = CGFloat(max(visible.count - 1, 0)) * 2
                let usable = max(proxy.size.width - gaps, 0)
                HStack(spacing: 2) {
                    ForEach(visible) { segment in
                        Rectangle()
                            .fill(segment.color)
                            .frame(width: max(3, usable * CGFloat(Double(segment.bytes) / Double(max(total, 1)))))
                    }
                    Spacer(minLength: 0)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
                .background(.fill.tertiary)
                .clipShape(.capsule)
                .overlay {
                    if contrast == .increased {
                        Capsule().strokeBorder(.primary.opacity(0.6), lineWidth: 1)
                    }
                }
                .animation(reduceMotion ? nil : .smooth(duration: 0.35), value: segments.map(\.bytes))
            }
            .frame(height: 10)
            .accessibilityHidden(true)

            if showsLegend {
                legend
            }
        }
    }

    private var legend: some View {
        // Flowing rows, so a long list wraps rather than truncating names.
        FlowLayout(spacing: 14, lineSpacing: 6) {
            ForEach(segments.filter { $0.bytes > 0 }) { segment in
                HStack(spacing: 5) {
                    Circle().fill(segment.color).frame(width: 8, height: 8)
                    Text(segment.title)
                        .foregroundStyle(.secondary)
                    Text(segment.bytes.formattedBytes)
                        .foregroundStyle(.tertiary)
                        .monospacedDigit()
                }
                .font(.caption)
                .accessibilityElement(children: .combine)
            }
        }
    }
}

/// Left-to-right wrapping layout for the legend.
struct FlowLayout: Layout {
    var spacing: CGFloat = 8
    var lineSpacing: CGFloat = 6

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let width = proposal.width ?? .infinity
        var x: CGFloat = 0, y: CGFloat = 0, lineHeight: CGFloat = 0, widest: CGFloat = 0
        for view in subviews {
            let size = view.sizeThatFits(.unspecified)
            if x > 0, x + size.width > width {
                y += lineHeight + lineSpacing
                x = 0
                lineHeight = 0
            }
            x += size.width + spacing
            widest = max(widest, x - spacing)
            lineHeight = max(lineHeight, size.height)
        }
        return CGSize(width: min(widest, width), height: y + lineHeight)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var x = bounds.minX, y = bounds.minY, lineHeight: CGFloat = 0
        for view in subviews {
            let size = view.sizeThatFits(.unspecified)
            if x > bounds.minX, x + size.width > bounds.maxX {
                y += lineHeight + lineSpacing
                x = bounds.minX
                lineHeight = 0
            }
            view.place(at: CGPoint(x: x, y: y), proposal: ProposedViewSize(size))
            x += size.width + spacing
            lineHeight = max(lineHeight, size.height)
        }
    }
}

/// A compact note: small icon, one or two lines of callout text, optionally an inline link.
/// Replaces paragraphs of fine print with something the eye can skip.
struct CleanUpNote<Accessory: View>: View {
    let text: String
    let symbol: String
    var tint: Color? = nil
    @ViewBuilder var accessory: Accessory

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Image(systemName: symbol)
                .foregroundStyle(tint.map(AnyShapeStyle.init) ?? AnyShapeStyle(.secondary))
                .imageScale(.small)
                .accessibilityHidden(true)
            Text(text)
                .foregroundStyle(tint.map(AnyShapeStyle.init) ?? AnyShapeStyle(.secondary))
                .fixedSize(horizontal: false, vertical: true)
            accessory
        }
        .font(.callout)
    }
}

extension CleanUpNote where Accessory == EmptyView {
    init(_ text: String, symbol: String, tint: Color? = nil) {
        self.init(text: text, symbol: symbol, tint: tint) { EmptyView() }
    }
}

// MARK: - Functional layer

/// The bar of actions that floats at the bottom of every step.
///
/// Installed with `safeAreaBar`, so the scroll view underneath extends its content beneath
/// the bar and draws the scroll edge effect where they meet; the buttons themselves are the
/// only glass. They share one `GlassEffectContainer`, which is what lets neighbouring glass
/// shapes sample one another rather than each rendering its own slab — and there is no glass
/// panel behind them, since glass cannot sit on glass.
struct GlassActionBar<Leading: View, Trailing: View>: View {
    @ViewBuilder var leading: Leading
    @ViewBuilder var trailing: Trailing

    var body: some View {
        GlassEffectContainer(spacing: 10) {
            HStack(spacing: 10) {
                leading
                Spacer(minLength: 12)
                trailing
            }
        }
        .controlSize(.large)
        .padding(.horizontal, 20)
        .padding(.vertical, 12)
    }
}

/// Status text that sits beside glass buttons over scrolling content: kept short, and on the
/// same adaptive glass the buttons use so it stays readable whatever scrolls beneath.
struct GlassStatusText: View {
    let text: String
    var symbol: String? = nil

    var body: some View {
        Group {
            if let symbol {
                Label(text, systemImage: symbol)
            } else {
                Text(text)
            }
        }
        .font(.callout)
        .foregroundStyle(.secondary)
        .lineLimit(1)
        .truncationMode(.tail)
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .floatingGlass(in: Capsule())
        .help(text)
    }
}

extension View {
    /// The page layout every Clean Up step shares: a column of content, centred and capped
    /// for reading width, with room underneath for the floating action bar.
    func cleanUpColumn(maxWidth: CGFloat = 760) -> some View {
        self
            .frame(maxWidth: maxWidth, alignment: .leading)
            .padding(.horizontal, 24)
            .padding(.vertical, 16)
            .frame(maxWidth: .infinity)
    }
}

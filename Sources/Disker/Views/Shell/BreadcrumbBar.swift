import DiskerCore
import SwiftUI

/// The path above the chart, as a row of glass capsules floating over it.
///
/// Each crumb is its own Liquid Glass shape sharing the chart's `GlassEffectContainer` and
/// carrying a `glassEffectID` keyed on the folder's path. That is what makes drilling in and
/// out *look* like this material rather than merely use it: a new capsule is derived from the
/// geometry of the one beside it, so the row grows and shrinks by morphing instead of fading.
///
/// The stack spacing deliberately matches the container's. Apple's rule is that a container
/// spaced wider than its interior stack makes the shapes blend at rest; matched, they stay
/// distinct while standing still and only merge while animating — which is exactly the
/// behaviour a path wants.
///
/// There is no track behind them any more. The old recessed fill existed because this row sat
/// inside a glass card and a second glass layer would have been glass on glass; now it floats
/// over the chart itself, so the chart is what it lenses.
struct BreadcrumbBar: View {
    @Bindable var model: AppModel
    let namespace: Namespace.ID
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    /// Deep drills keep the disk, an overflow menu, and the last two folders. A path eight
    /// capsules long pushed the legend off the bar and truncated every name to an ellipsis.
    private static let maximumVisible = 4

    var body: some View {
        // Rows carry their folder with them. When the path gets shorter, SwiftUI can redraw a
        // row that is about to go before it drops it, so a row that looked its folder up by
        // position in the live path read past the end and crashed.
        let path = Array(model.breadcrumb.enumerated())
        HStack(spacing: 12) {
            if path.count > Self.maximumVisible {
                crumb(node: path[0].element, index: 0)
                overflowMenu(hidden: Array(path[1..<(path.count - 2)]))
                ForEach(path.suffix(2), id: \.offset) { index, node in
                    crumb(node: node, index: index)
                }
            } else {
                ForEach(path, id: \.offset) { index, node in
                    crumb(node: node, index: index)
                }
            }
        }
        .animation(
            reduceMotion ? nil : .spring(response: 0.35, dampingFraction: 0.85),
            value: model.breadcrumb.count)
    }

    private func overflowMenu(hidden: [(offset: Int, element: FileNode)]) -> some View {
        Menu {
            ForEach(hidden.reversed(), id: \.offset) { index, node in
                Button(node.name) { model.drillUp(to: index) }
            }
        } label: {
            Image(systemName: "ellipsis")
                .font(.subheadline.weight(.semibold))
                .padding(.horizontal, 12)
                .padding(.vertical, 9)
                .contentShape(.capsule)
        }
        .menuStyle(.button)
        .buttonStyle(.plain)
        .menuIndicator(.hidden)
        .fixedSize()
        .floatingGlass(in: Capsule(), interactive: true)
        .glassEffectID("crumb-overflow", in: namespace)
        .help("Folders between \(model.volumeDisplayName) and here")
        .accessibilityLabel("More folders in the path")
    }

    @ViewBuilder
    private func crumb(node: FileNode, index: Int) -> some View {
        let isCurrent = index == model.breadcrumb.count - 1
        let path = model.absolutePath(forDepth: index)

        Button {
            model.drillUp(to: index)
        } label: {
            HStack(spacing: 5) {
                // The disk itself is worth naming as a disk; every other crumb is a folder
                // and an icon on each would just be visual noise.
                if index == 0 {
                    Image(systemName: model.selectedVolume?.symbolName ?? "internaldrive")
                        .font(.system(size: 11, weight: .semibold))
                }
                Text(index == 0 ? model.volumeDisplayName : node.name)
                    .font(isCurrent ? .headline : .subheadline)
                    .lineLimit(1)
                    // Ancestors truncate before the folder you are actually looking at does.
                    .layoutPriority(isCurrent ? 2 : 1)
            }
            // Emphasis comes from type and vibrancy, not from a second material or a tint.
            .foregroundStyle(isCurrent ? AnyShapeStyle(.primary) : AnyShapeStyle(.secondary))
            .padding(.horizontal, 12)
            .padding(.vertical, 7)
            // Applied to the label, so the whole chip is clickable rather than just the
            // glyphs inside it.
            .contentShape(.capsule)
        }
        .buttonStyle(.plain)
        .floatingGlass(in: Capsule(), interactive: true)
        .glassEffectID(path, in: namespace)
        // No hover tracking: `interactive` glass illuminates from within on its own, and
        // spreads that response to the neighbouring shapes in the same container.
        // The breadcrumb names where you are, so it is where people reach for the path.
        // Offered on every crumb, not just the last, so an ancestor's path is reachable
        // without navigating to it first.
        .contextMenu {
            Button("Copy Path") { model.copyPath(depth: index) }
            Button("Reveal in Finder") { model.revealInFinder(depth: index) }
        }
        .help(path)
        .accessibilityLabel(
            isCurrent
                ? "\(model.displayName(of: node) ?? node.name), current folder"
                : "Go to \(model.displayName(of: node) ?? node.name)")
    }
}

/// The bar across the top of the chart: where you are on the left, what the colours mean on
/// the right, laid out together so neither runs into the other.
///
/// The path is measured first and keeps what it needs; the legend gets the rest and shows as
/// many whole entries as fit, then folds into a single "Legend" button on narrow windows.
struct ChartTopBar: View {
    @Bindable var model: AppModel
    let namespace: Namespace.ID

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            BreadcrumbBar(model: model, namespace: namespace)
                .layoutPriority(1)
            Spacer(minLength: 0)
            // Categories with nothing measured are left out: "Documents 0 bytes" read as a
            // fact when the folder was skipped without Full Disk Access.
            let totals = model.legendTotals.filter { $0.size > 0 }
            if model.currentRoot != nil, !totals.isEmpty {
                ViewThatFits(in: .horizontal) {
                    // Down to three entries inline, or all of them when there are fewer.
                    ForEach(
                        Array(stride(from: totals.count, through: min(3, totals.count), by: -1)),
                        id: \.self
                    ) { count in
                        CategoryLegend(totals: Array(totals.prefix(count)))
                            .padding(.horizontal, 18)
                            .padding(.vertical, 10)
                            .fixedSize()
                            .floatingGlass(in: Capsule())
                    }
                    CompactLegend(totals: totals)
                }
            }
        }
    }
}

/// The legend folded into one control, for windows too narrow to show it inline.
private struct CompactLegend: View {
    let totals: [CategoryTotal]

    var body: some View {
        Menu {
            ForEach(totals) { entry in
                Text("\(entry.category.rawValue) — \(entry.size.formattedBytes)")
            }
        } label: {
            HStack(spacing: 4) {
                ForEach(totals.prefix(4)) { entry in
                    Circle().fill(entry.category.color).frame(width: 8, height: 8)
                }
                Text("Legend").font(.subheadline)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 9)
            .contentShape(.capsule)
        }
        .menuStyle(.button)
        .buttonStyle(.plain)
        .menuIndicator(.hidden)
        .fixedSize()
        .floatingGlass(in: Capsule(), interactive: true)
        .accessibilityLabel("Chart legend")
    }
}

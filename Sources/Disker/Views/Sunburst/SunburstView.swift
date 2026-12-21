import DiskerCore
import SwiftUI

struct SunburstView: View {
    @Bindable var model: AppModel
    /// Shared with the breadcrumb, so the hub and the path render in one sampling pass and
    /// respond to each other's interaction.
    let namespace: Namespace.ID
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    /// Drives the hub's own affordance. Kept here rather than read from the model: nothing
    /// outside this view needs to know the pointer is over the hub.
    @State private var hubHovered = false
    /// True while the pointer is held down on the hub, so the whole hub — glass and figures
    /// together — swells under the press and springs back on release.
    @State private var hubPressed = false

    private let hubFraction: CGFloat = 0.30

    /// How far the hub is drawn beyond the chart's inner hole, as a multiple of it.
    ///
    /// The overlap is the point: glass with nothing behind it renders as a flat disc, so the
    /// first ring has to pass under the hub's edge for it to lens anything. Anything that
    /// must stay clear of the hub — the ring-0 glyphs — has to be placed against this too.
    private let hubOverlap: CGFloat = 1.22

    var body: some View {
        GeometryReader { geometry in
            let size = min(geometry.size.width, geometry.size.height)
            let center = CGPoint(x: geometry.size.width / 2, y: geometry.size.height / 2)
            let outerRadius = size / 2 - 8
            let innerRadius = outerRadius * hubFraction
            let ringWidth = (outerRadius - innerRadius) / CGFloat(SunburstLayout.Options().maxRings)

            ZStack {
                // The rings for one folder. A new folder's rings grow out of the hub to the
                // edge — the chart expands rather than swapping — while the old ones lift
                // away. Scoped to the rings: the hub and the glass above them never move.
                ZStack {
                    ZStack {
                        // Static base layer: depends only on `segments` / `segmentsVersion`
                        // and geometry, NEVER on hover or selection. Hovering across wedges
                        // no longer repaints hundreds of gradients on every pointer event.
                        SunburstBaseCanvas(
                            segments: model.segments,
                            version: model.segmentsVersion,
                            center: center,
                            innerRadius: innerRadius,
                            ringWidth: ringWidth,
                            hubOverlap: hubOverlap
                        )
                        .equatable()

                        // Lightweight highlight overlay: redraws at most the 1–2
                        // hovered/selected wedges on top of the static base canvas.
                        SunburstHighlightOverlay(
                            model: model,
                            center: center,
                            innerRadius: innerRadius,
                            ringWidth: ringWidth,
                            hubOverlap: hubOverlap
                        )
                    }
                    .id(chartKey)
                    .transition(ringTransition)
                }
                .animation(reduceMotion ? nil : .smooth(duration: 0.5), value: chartKey)
                // All pointer handling goes through AppKit. SwiftUI's tap gestures delay a
                // single click until the double-click interval elapses, which made every
                // selection feel sluggish; clickCount on mouse-down has no such wait.
                .overlay {
                    ClickCatcher(
                        onClick: { location, count in
                            guard !model.isProvisional, !model.isScanning else { return }
                            let hit = segment(
                                at: location, center: center,
                                innerRadius: innerRadius, ringWidth: ringWidth)
                            if count >= 2 {
                                guard let hit, hit.node.isDirectory, !hit.node.children.isEmpty
                                else { return }
                                withAnimation(
                                    reduceMotion
                                        ? nil : .spring(response: 0.4, dampingFraction: 0.85)
                                ) {
                                    model.drillDown(into: hit)
                                }
                            } else {
                                withAnimation(
                                    reduceMotion
                                        ? nil : .spring(response: 0.3, dampingFraction: 0.9)
                                ) {
                                    model.selectFromClick(hit)
                                }
                            }
                        },
                        onRightClick: { location in
                            guard !model.isProvisional, !model.isScanning else { return }
                            // Select what was right-clicked so the menu and the inspector
                            // agree about the target.
                            if let hit = segment(
                                at: location, center: center,
                                innerRadius: innerRadius, ringWidth: ringWidth)
                            {
                                withAnimation(
                                    reduceMotion
                                        ? nil : .spring(response: 0.3, dampingFraction: 0.9)
                                ) {
                                    model.selectFromClick(hit)
                                }
                            }
                        },
                        onMove: { location in
                            let next = location.flatMap {
                                segment(
                                    at: $0, center: center,
                                    innerRadius: innerRadius, ringWidth: ringWidth)
                            }
                            // Guard on segment ID so moving the pointer within the same wedge
                            // triggers zero @Observable writes and zero SwiftUI invalidations.
                            if next?.id != model.hoveredSegment?.id {
                                model.hoveredSegment = next
                            }
                        })
                }

                // Deliberately wider than the hole it sits in, so the first ring passes
                // beneath its edge. Sized to `innerRadius` exactly, the hub covered the one
                // part of the chart with nothing in it — glass with nothing behind it is
                // just a dark disc, which is precisely what it looked like.
                hub(radius: innerRadius * hubOverlap)
            }
            .frame(width: geometry.size.width, height: geometry.size.height)
            .contextMenu {
                if !model.isProvisional, !model.isScanning,
                    let segment = model.hoveredSegment ?? model.selectedSegment
                {
                    Button("Reveal in Finder") { model.revealInFinder(segment) }
                    Button("Copy Path") { model.copyPath(segment) }
                    Divider()
                    Button("Move to Trash", role: .destructive) {
                        model.requestDeletion(of: segment)
                    }
                    // Aggregates stand for many files at once and provisional scan data is
                    // incomplete — destructive actions stay disabled for both.
                    .disabled(
                        segment.node.kind == .aggregate
                            || segment.components.isEmpty
                            || !model.canPerformDestructiveActions)
                }
            }
            // The chart is a single accessibility element with a readable summary. Exposing
            // thousands of individual wedges to VoiceOver would be unusable; the inspector
            // and sidebar carry the per-item detail.
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(accessibilitySummary)
            // The hub's own label is swallowed by the element above, so its action is
            // republished here — otherwise selecting the charted folder would be reachable
            // by pointer only.
            .accessibilityAction(named: "Select this folder") {
                if !model.isProvisional, !model.isScanning {
                    model.selectCurrentRoot()
                }
            }
        }
    }

    /// How large the hub's glass is drawn: larger under the pointer, larger again under a
    /// press. Kept modest so the first ring beneath the overhang does not visibly shift.
    private func hubScale(_ isInteractive: Bool) -> CGFloat {
        guard isInteractive else { return 1 }
        return hubPressed ? 1.07 : (hubHovered ? 1.04 : 1)
    }

    /// How large the hub's figures are drawn. They grow more than the glass, so the expansion
    /// reads in the text itself rather than only in the rim.
    private func hubTextScale(_ isInteractive: Bool) -> CGFloat {
        guard isInteractive else { return 1 }
        return hubPressed ? 1.18 : (hubHovered ? 1.12 : 1)
    }

    /// Which folder the rings describe. Names rather than node identity, so a rescan that
    /// rebuilds the same folder does not replay the expansion.
    private var chartKey: String {
        model.isScanning ? "scanning" : model.breadcrumb.map(\.name).joined(separator: "/")
    }

    /// New rings sweep outward from the hub to the rim; old ones lift away quickly, so the two
    /// charts are never both legible at once.
    private var ringTransition: AnyTransition {
        guard !reduceMotion else { return .identity }
        return .asymmetric(
            insertion: .modifier(
                active: RingReveal(progress: 0.3), identity: RingReveal(progress: 1)),
            removal: .modifier(
                active: RingLift(amount: 1), identity: RingLift(amount: 0)
            ).animation(.easeOut(duration: 0.18)))
    }

    private var accessibilitySummary: String {
        guard let root = model.displayedRoot else { return "Storage chart, no data" }
        let rootName = model.displayName(of: root) ?? root.name
        let top = root.children.prefix(5)
            .map { "\($0.name), \($0.size.formattedBytes)" }
            .joined(separator: "; ")
        return "Storage chart for \(rootName), \(root.size.formattedBytes). Largest items: \(top)"
    }

    private func segment(
        at location: CGPoint, center: CGPoint, innerRadius: CGFloat, ringWidth: CGFloat
    ) -> SunburstSegment? {
        model.segmentHitIndex.segment(
            at: (x: Double(location.x - center.x), y: Double(location.y - center.y)),
            innerRadius: Double(innerRadius),
            ringWidth: Double(ringWidth))
    }

    /// The third line: a wedge's share of the folder being charted, or how full the disk is
    /// when nothing is under the pointer.
    ///
    /// Naming what the percentage is *of* matters here. A bare "1.4%" beneath a folder name
    /// invites reading it as a share of the whole disk, which it is not — it is a share of
    /// whatever the chart is currently rooted at.
    private func hubCaption(root: FileNode?, focus: SunburstSegment?) -> String? {
        // The charted folder is not a share of itself. Selecting it from the hub made the
        // readout say "Data — 100.0% of Data", so the folder falls back to the disk figure,
        // which is the one fact about it the chart does not already state.
        if let focus, focus.node !== root {
            guard let total = root?.size, total > 0 else { return nil }
            let share = Double(focus.node.size) / Double(total) * 100
            let name = model.displayName(of: root) ?? "this folder"
            // Rounding a sliver to "0.0%" reads as "nothing", which is not the same as
            // "too small to show".
            return share < 0.05
                ? "under 0.1% of \(name)"
                : String(format: "%.1f%% of %@", share, name)
        }
        guard let volume = model.volume else { return nil }
        // The figure above is what the scan found, not what the disk reports as used, so the
        // caption says which one it is rather than putting a disk percentage under it.
        return "found of \(volume.usedCapacity.formattedBytes) used"
    }

    /// Follows the pointer: the hub takes on the colour of the wedge under it, which makes
    /// the connection between chart and readout immediate.
    private var hubTint: Color {
        (model.hoveredSegment ?? model.selectedSegment)?.category.color
            ?? StorageCategory.users.color
    }

    /// Whatever the hub is currently describing: the wedge under the pointer, the selected
    /// one, or the chart's own root when neither applies. Matches `hubTint`, so the colour
    /// and the figures always refer to the same thing.
    private var hubFocus: SunburstSegment? {
        model.hoveredSegment ?? model.selectedSegment
    }

    @ViewBuilder
    private func hub(radius: CGFloat) -> some View {
        let root = model.displayedRoot
        let rootDisplayName = model.displayName(of: root)
        let focus = hubFocus
        let isInteractive = !model.isProvisional && !model.isScanning
        let isSelected = model.selectedSegment?.id == -1
        VStack(spacing: 2) {
            // The figure and the label have to describe the same thing. The size was always
            // the chart root's while the name followed the pointer, so hovering a 3 GB
            // folder inside a 212 GB volume read as "Library — 212.03 GB".
            Text((focus?.node.size ?? root?.size)?.formattedBytes ?? "—")
                .font(.system(size: max(14, radius * 0.20), weight: .semibold, design: .rounded))
                .foregroundStyle(.primary)
                .lineLimit(1)
                .minimumScaleFactor(0.7)
                // Digits roll in place rather than cross-fading two strings of different
                // widths, which slid the old figure up and to the left as it faded.
                .contentTransition(.numericText())
                .frame(maxWidth: .infinity)
            Text(model.displayName(of: focus?.node ?? root) ?? "Used")
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .minimumScaleFactor(0.8)
                .frame(maxWidth: .infinity)
            // The third line is where the hub says what clicking it does. A circle of
            // figures gives no hint that it is a control at all, and the action it performs
            // now — selecting the folder being charted — has no other entry point, so the
            // hint replaces the caption while the pointer is on it rather than waiting for a
            // tooltip.
            if hubHovered, root != nil, isInteractive {
                // Text alone, no glyph. A `Label` centres the icon and the text *together*,
                // which pushed the words about half a glyph-width right of the size and name
                // stacked above them — three lines in a circle, and the middle one visibly
                // off-axis. The pointer cursor and the hub's lift already say "clickable"; the
                // symbol was buying nothing worth breaking the column for.
                Text(isSelected ? "Selected" : "Click to select this folder")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                    .minimumScaleFactor(0.7)
            } else if let caption = hubCaption(root: root, focus: focus) {
                Text(caption)
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .minimumScaleFactor(0.7)
            }
        }
        // Every line spans the hub's full width, so a change of text never changes a frame
        // and the column stays on the hub's centre while it animates.
        .animation(reduceMotion ? nil : .smooth(duration: 0.35), value: chartKey)
        // Grow the figures about the hub's centre, ahead of the glass, so the expansion reads
        // in the text itself. Even pressed they stay well inside the rim.
        .scaleEffect(hubTextScale(isInteractive))
        .padding(radius * 0.18)
        .frame(width: radius * 2, height: radius * 2)
        // …and grow the glass by its frame, not by a scale effect. Inside a glass container a
        // scale effect enlarges the shape about its centre but leaves the content pinned to
        // the shape's top-left, so the text slid up and to the left without growing.
        .frame(width: radius * 2 * hubScale(isInteractive), height: radius * 2 * hubScale(isInteractive))
        // The one tinted surface in the app. Tint is adaptive tone mapping rather than a
        // colour wash — it remaps a range of tones against the brightness underneath — so a
        // light touch is enough to tie the readout to the wedge the pointer is on. Heavier
        // than this and it stops reading as glass and starts reading as coloured plastic,
        // and Apple's warning applies: when everything is tinted, nothing stands out.
        // Not `interactive` glass. Its press response swells the material but leaves the
        // figures inside at their old size and position, so a click read as the text sliding
        // up and to the left rather than the hub growing. The press is drawn below instead,
        // scaling glass and text as one object.
        .floatingGlass(in: Circle(), tint: hubTint.opacity(0.18))
        .glassEffectID("hub", in: namespace)
        // A hair larger under the pointer, so the shape itself answers "is this clickable?"
        // before the label does, and larger again under a press, released on a springy curve
        // so it settles back like the system's own glass.
        .animation(
            reduceMotion ? nil : .spring(response: 0.25, dampingFraction: 0.85),
            value: hubHovered)
        .animation(
            reduceMotion
                ? nil
                : (hubPressed
                    ? .spring(response: 0.2, dampingFraction: 0.8)
                    : .spring(response: 0.38, dampingFraction: 0.55)),
            value: hubPressed)
        .simultaneousGesture(
            DragGesture(minimumDistance: 0)
                .onChanged { _ in
                    if isInteractive, !hubPressed { hubPressed = true }
                }
                .onEnded { _ in hubPressed = false })
        // Hit testing stays at the hole's real radius. The extra 22% exists to give the
        // material something to lens, and it should not also swallow clicks on the first
        // ring that now passes underneath it.
        .contentShape(Circle().scale(1 / hubOverlap))
        .onHover { inside in
            guard isInteractive else {
                if hubHovered {
                    hubHovered = false
                    NSCursor.arrow.set()
                }
                return
            }
            hubHovered = inside
            // The pointer is the other half of the affordance, and it is the half that
            // works before the user has read anything.
            if inside {
                NSCursor.pointingHand.set()
            } else {
                NSCursor.arrow.set()
            }
        }
        .onTapGesture {
            guard isInteractive else { return }
            // Selects the folder the chart is centred on — the one thing on screen that has
            // no wedge to click. Stepping back out used to live here, which made the hub the
            // only control whose click undid the gesture that reached it; the breadcrumb
            // above already goes up, as does ⌘↑.
            withAnimation(reduceMotion ? nil : .spring(response: 0.3, dampingFraction: 0.9)) {
                model.selectCurrentRoot()
            }
        }
        .help(
            isInteractive
                ? (rootDisplayName.map { "Select \($0) — shows its details in the inspector" }
                    ?? "Select this folder")
                : (rootDisplayName.map { "Scanning \($0)…" } ?? "Scanning…"))
        .accessibilityAddTraits(isInteractive ? .isButton : [])
        .accessibilityLabel(
            isInteractive
                ? (rootDisplayName.map { "Select \($0)" } ?? "Select this folder")
                : (rootDisplayName.map { "Scanning \($0)" } ?? "Scanning"))
    }
}

/// Static base rendering of every sunburst wedge. Isolated from hover/selection state and
/// gated by `Equatable` so pointer movement never repaints the full chart.
private struct SunburstBaseCanvas: View, Equatable {
    let segments: [SunburstSegment]
    let version: Int
    let center: CGPoint
    let innerRadius: CGFloat
    let ringWidth: CGFloat
    let hubOverlap: CGFloat

    nonisolated static func == (lhs: SunburstBaseCanvas, rhs: SunburstBaseCanvas) -> Bool {
        lhs.version == rhs.version
            && lhs.center == rhs.center
            && lhs.innerRadius == rhs.innerRadius
            && lhs.ringWidth == rhs.ringWidth
    }

    var body: some View {
        Canvas { context, _ in
            for segment in segments {
                SunburstRenderer.drawSegment(
                    segment,
                    in: &context,
                    center: center,
                    innerRadius: innerRadius,
                    ringWidth: ringWidth,
                    hubOverlap: hubOverlap,
                    highlighted: false
                )
            }
        }
        .allowsHitTesting(false)
    }
}

/// Lightweight overlay that draws only the 1–2 currently hovered or selected wedges.
private struct SunburstHighlightOverlay: View {
    @Bindable var model: AppModel
    let center: CGPoint
    let innerRadius: CGFloat
    let ringWidth: CGFloat
    let hubOverlap: CGFloat

    var body: some View {
        let hovered = model.hoveredSegment
        let selected = model.selectedSegment
        Canvas { context, _ in
            if let selected, selected.ring >= 0 {
                SunburstRenderer.drawSegment(
                    selected,
                    in: &context,
                    center: center,
                    innerRadius: innerRadius,
                    ringWidth: ringWidth,
                    hubOverlap: hubOverlap,
                    highlighted: true
                )
            }
            if let hovered, hovered.ring >= 0, hovered.id != selected?.id {
                SunburstRenderer.drawSegment(
                    hovered,
                    in: &context,
                    center: center,
                    innerRadius: innerRadius,
                    ringWidth: ringWidth,
                    hubOverlap: hubOverlap,
                    highlighted: true
                )
            }
        }
        .allowsHitTesting(false)
    }
}

/// Shared wedge renderer used by both the static base canvas and the highlight overlay.
private enum SunburstRenderer {
    static func drawSegment(
        _ segment: SunburstSegment,
        in context: inout GraphicsContext,
        center: CGPoint,
        innerRadius: CGFloat,
        ringWidth: CGFloat,
        hubOverlap: CGFloat,
        highlighted: Bool
    ) {
        let ringInner = innerRadius + CGFloat(segment.ring) * ringWidth
        let ringOuter = ringInner + ringWidth - 1.5
        guard ringOuter > ringInner else { return }

        // Canvas angles run counter-clockwise from 3 o'clock; layout angles run clockwise
        // from 12. Rotating by -90° converts between them.
        let start = Angle(radians: segment.startAngle - .pi / 2)
        let end = Angle(radians: segment.endAngle - .pi / 2)

        var path = Path()
        path.addArc(center: center, radius: ringOuter, startAngle: start, endAngle: end, clockwise: false)
        path.addArc(center: center, radius: ringInner, startAngle: end, endAngle: start, clockwise: true)
        path.closeSubpath()

        // Precomputed gradient: zero per-frame NSColor space conversions.
        context.fill(
            path,
            with: .radialGradient(
                segment.category.ringGradient(ring: segment.ring, highlighted: highlighted),
                center: center,
                startRadius: ringInner,
                endRadius: ringOuter))

        // Inner highlight along the leading edge of each ring, mimicking light refracting
        // through the thickness of the band.
        var innerEdge = Path()
        innerEdge.addArc(
            center: center, radius: ringInner + 0.5, startAngle: start, endAngle: end,
            clockwise: false)
        context.stroke(innerEdge, with: .color(.white.opacity(0.28)), lineWidth: 1)

        context.stroke(path, with: .color(.black.opacity(0.18)), lineWidth: 0.5)

        if highlighted {
            context.stroke(path, with: .color(.white.opacity(0.95)), lineWidth: 2)
        }

        // Only label wedges with room for a glyph — anything smaller becomes visual noise.
        if segment.ring == 0, segment.sweep > 0.5 {
            let bandInner = max(ringInner, innerRadius * hubOverlap)
            let fits = (ringOuter - bandInner) / 2 - 1
            let badgeRadius = min(ringWidth * 0.30, 20, fits)

            guard badgeRadius >= 7 else { return }

            let placement = bandInner + badgeRadius + 1
            let angle = segment.midAngle - .pi / 2
            let point = CGPoint(
                x: center.x + cos(angle) * placement,
                y: center.y + sin(angle) * placement)

            let badge = Path(
                ellipseIn: CGRect(
                    x: point.x - badgeRadius, y: point.y - badgeRadius,
                    width: badgeRadius * 2, height: badgeRadius * 2))
            context.fill(badge, with: .color(.white.opacity(0.28)))
            context.stroke(badge, with: .color(.white.opacity(0.45)), lineWidth: 1)

            var symbol = context.resolve(Image(systemName: segment.category.symbolName))
            symbol.shading = .color(.white.opacity(0.95))
            context.draw(symbol, at: point)
        }
    }
}

/// Reveals the rings from the centre outward: a circular mask that grows from the hub to past
/// the rim, with a slight scale so the rings feel like they unfold rather than wipe.
private struct RingReveal: ViewModifier, @preconcurrency Animatable {
    var progress: CGFloat

    var animatableData: CGFloat {
        get { progress }
        set { progress = newValue }
    }

    func body(content: Content) -> some View {
        content
            .scaleEffect(0.94 + 0.06 * progress)
            .mask { Circle().scale(max(progress, 0.001) * 1.06) }
    }
}

/// The outgoing rings: a touch larger and fading, as if the chart moved past them.
private struct RingLift: ViewModifier {
    var amount: CGFloat

    func body(content: Content) -> some View {
        content
            .scaleEffect(1 + 0.06 * amount)
            .opacity(1 - amount)
    }
}

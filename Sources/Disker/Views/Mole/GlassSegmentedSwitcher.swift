import SwiftUI

/// A segmented switcher on Liquid Glass whose selection moves the way Apple's own glass
/// controls do: the highlight glides to the new segment and stretches on the way, its leading
/// edge arriving first and the trailing edge catching up, so it reads as one liquid shape
/// rather than a thumb that teleports.
///
/// The track is the only glass. The highlight is a plain fill inside it, as in the system
/// segmented control, never a second glass layer: glass cannot sample glass.
struct GlassSegmentedSwitcher<Value: Hashable>: View {
    let label: String
    let options: [Value]
    @Binding var selection: Value
    let title: (Value) -> String
    /// Runs inside the animated transaction that changes the selection, with the old and new
    /// values, so the page underneath can move in the same direction as the highlight.
    var willSelect: (Value, Value) -> Void = { _, _ in }

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.isEnabled) private var isEnabled

    @State private var frames: [Value: CGRect] = [:]
    @State private var leadingEdge: CGFloat = 0
    @State private var trailingEdge: CGFloat = 0
    @State private var hovered: Value?

    private let space = "GlassSegmentedSwitcher"

    var body: some View {
        HStack(spacing: 2) {
            ForEach(options, id: \.self) { option in
                segment(option)
            }
        }
        .coordinateSpace(.named(space))
        .background(alignment: .topLeading) { highlight }
        .padding(4)
        .floatingGlass(in: Capsule())
        .accessibilityElement(children: .contain)
        .accessibilityLabel(label)
        .onChange(of: selection) { _, _ in snapToSelection() }
    }

    private func segment(_ option: Value) -> some View {
        let isSelected = option == selection
        return Button {
            choose(option)
        } label: {
            Text(title(option))
                .foregroundStyle(isSelected ? AnyShapeStyle(.primary) : AnyShapeStyle(.secondary))
                .padding(.horizontal, 14)
                .frame(height: 28)
                .background {
                    // Hover is the only state the track shows besides the selection, and it
                    // fades rather than snaps.
                    Capsule()
                        .fill(.fill.quaternary)
                        .opacity(hovered == option && !isSelected && isEnabled ? 1 : 0)
                }
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .onHover { inside in
            withAnimation(reduceMotion ? nil : .easeOut(duration: 0.15)) {
                hovered = inside ? option : (hovered == option ? nil : hovered)
            }
        }
        .onGeometryChange(for: CGRect.self) { $0.frame(in: .named(space)) } action: { frame in
            frames[option] = frame
            if option == selection { snapToSelection() }
        }
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }

    private var highlight: some View {
        Capsule()
            .fill(.fill.secondary)
            .frame(width: max(trailingEdge - leadingEdge, 0), height: 28)
            .offset(x: leadingEdge, y: frames[selection]?.minY ?? 0)
            .opacity(frames[selection] == nil ? 0 : 1)
    }

    private func choose(_ option: Value) {
        guard option != selection else { return }
        let from = selection
        let target = frames[option]

        if reduceMotion || target == nil {
            willSelect(from, option)
            selection = option
            return
        }

        // The edge facing the direction of travel leads on a quick spring; the other follows
        // on a softer one. Between them the highlight stretches, then settles to the
        // segment's width — the liquid part of Liquid Glass.
        let forward = (target!.minX) > (frames[from]?.minX ?? 0)
        let lead = Animation.spring(response: 0.26, dampingFraction: 0.74)
        let follow = Animation.spring(response: 0.42, dampingFraction: 0.82)
        withAnimation(forward ? follow : lead) { leadingEdge = target!.minX }
        withAnimation(forward ? lead : follow) { trailingEdge = target!.maxX }

        withAnimation(.smooth(duration: 0.32)) {
            willSelect(from, option)
            selection = option
        }
    }

    /// Puts the highlight on the selected segment without animating: on first layout, after a
    /// resize, and when something other than a click changes the selection.
    private func snapToSelection() {
        guard let frame = frames[selection] else { return }
        if abs(frame.minX - leadingEdge) < 0.5, abs(frame.maxX - trailingEdge) < 0.5 { return }
        // A click already animated the edges there; only an outside change lands here with
        // the edges elsewhere, and that should not slide.
        var transaction = Transaction()
        transaction.disablesAnimations = true
        withTransaction(transaction) {
            leadingEdge = frame.minX
            trailingEdge = frame.maxX
        }
    }
}

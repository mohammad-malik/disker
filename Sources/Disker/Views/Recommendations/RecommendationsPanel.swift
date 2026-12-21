import DiskerCore
import SwiftUI

/// Disker's own cleanup suggestions, grouped by how much scrutiny each deserves.
///
/// Distinct from Clean Up: Mole knows about system and app caches, while this works
/// from the scanned tree and finds things specific to how the disk is actually laid out —
/// a 4 GB node_modules in a project abandoned last year.
///
/// Built on `List` rather than `ScrollView` + `LazyVStack`. The previous version nested a
/// plain `ForEach` inside each tier's `VStack`, so the outer `LazyVStack` had only three
/// children and every one of the ~1,300 rows was constructed up front — the laziness bought
/// nothing. `List` is backed by `NSTableView` and only realises visible rows, which is what
/// makes a list this size usable at all.
struct RecommendationsPanel: View {
    @Bindable var model: AppModel

    /// Which collapsed families are open.
    ///
    /// Held here rather than in each row so it survives scrolling — `List` throws rows away
    /// as they leave the screen, and per-row `@State` went with them, collapsing groups the
    /// user had just opened. Keyed on the cluster's stable id, not on its members, whose ids
    /// are fresh on every analysis pass.
    ///
    /// Scene storage rather than `@State`, so the open families are still open after a visit
    /// to another section, which rebuilds this view.
    @SceneStorage("RecommendationsExpanded") private var expandedStorage = ""
    private var expanded: Set<String> {
        get { Set(expandedStorage.split(separator: "\n").map(String.init)) }
        nonmutating set { expandedStorage = newValue.sorted().joined(separator: "\n") }
    }
    @Environment(\.openWindow) private var openWindow

    /// A review-tier item waiting on its confirmation. Safe items act on the click with ⌘Z;
    /// these are things Disker is less sure of, so they get one sentence first.
    @State private var pendingReview: Recommendation?

    private var isAnalyzing: Bool {
        if case .scanning = model.scanState { return true }
        if case .loaded = model.scanState { return model.recommendationsPending }
        return false
    }

    var body: some View {
        Group {
            if isAnalyzing && model.recommendations.isEmpty {
                VStack(spacing: 12) {
                    ProgressView()
                    Text("Analyzing…")
                        .font(.headline)
                    Text("Looking for build folders, caches and large files you no longer open.")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                }
                .padding()
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if model.recommendations.isEmpty {
                ContentUnavailableView {
                    Label("Nothing Obvious to Remove", systemImage: "checkmark.circle")
                } description: {
                    Text(
                        "Disker found no build folders or large files you no longer open. "
                            + "Clean Up may still find caches and logs.")
                } actions: {
                    Button("Open Clean Up") { model.select(.cleanUp) }
                    if let bytes = appleIntelligenceBytes {
                        Button("Remove \(bytes.formattedBytes) of Apple Intelligence Models…") {
                            openWindow(id: DebloatWindow.id)
                        }
                    }
                }
            } else {
                list
            }
        }
        .confirmationDialog(
            reviewTitle, isPresented: reviewBinding, titleVisibility: .visible, presenting: pendingReview
        ) { item in
            Button("Move to Trash", role: .destructive) { model.act(on: item) }
                .disabled(!model.canPerformDestructiveActions)
            Button("Show in Finder") {
                NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: item.path)])
            }
            Button("Cancel", role: .cancel) {}
        } message: { item in
            Text(item.detail + " You can put it back with ⌘Z or from the Trash.")
        }
    }

    private var reviewTitle: String {
        guard let item = pendingReview else { return "" }
        return "Move \(item.title) (\(item.size.formattedBytes)) to the Trash?"
    }

    private var reviewBinding: Binding<Bool> {
        Binding(get: { pendingReview != nil }, set: { if !$0 { pendingReview = nil } })
    }

    /// Safe items go straight to the Trash. Review items ask first.
    private func act(on item: Recommendation) {
        if item.tier == .review, item.action == .moveToTrash {
            pendingReview = item
        } else {
            model.act(on: item)
        }
    }

    private var summary: some View {
        let safe = model.recommendationGroups.first { $0.tier == .safe }?.totalSize ?? 0
        let review = model.recommendationGroups.first { $0.tier == .review }?.totalSize ?? 0
        return VStack(alignment: .leading, spacing: 4) {
            Text(safe > 0 ? "\(safe.formattedBytes) can be removed safely" : "Nothing removable without a look")
                .font(.title3.weight(.semibold))
            // Emptying the Trash is the one suggestion ⌘Z cannot reverse, so the promise is
            // narrowed whenever it is on the list.
            Text(
                (review > 0 ? "\(review.formattedBytes) more is worth reviewing. " : "")
                    + (listsEmptyTrash
                        ? "Everything except emptying the Trash goes to the Trash, so ⌘Z brings it back."
                        : "Everything goes to the Trash, so ⌘Z brings it back."))
                .font(.callout)
                .foregroundStyle(.secondary)
        }
        .monospacedDigit()
        .padding(.vertical, 6)
    }

    private var listsEmptyTrash: Bool {
        model.recommendations.contains { $0.action == .emptyTrash }
    }

    /// The model figure when there is one worth offering. Not a tier of its own: the
    /// models are not files Disker can trash, they go through RemoveMacAI's review, so
    /// this only points there.
    private var appleIntelligenceBytes: UInt64? {
        guard let bytes = model.appleIntelligenceBytes, bytes > 0 else { return nil }
        return bytes
    }

    private var list: some View {
        List {
            Section { summary }
            if let bytes = appleIntelligenceBytes {
                Section {
                    DebloatSuggestionRow(bytes: bytes) { openWindow(id: DebloatWindow.id) }
                }
            }
            ForEach(model.recommendationGroups) { group in
                Section {
                    ForEach(group.entries) { entry in
                        switch entry {
                        case .single(let item):
                            RecommendationRow(item: item, model: model, act: act)
                        case .cluster(let cluster):
                            ClusterRow(
                                cluster: cluster, model: model,
                                isExpanded: expanded.contains(cluster.id),
                                toggle: { toggle(cluster.id) })
                            if expanded.contains(cluster.id) {
                                ForEach(cluster.items) { item in
                                    RecommendationRow(item: item, model: model, act: act, nested: true)
                                }
                            }
                        }
                    }
                } header: {
                    HStack {
                        Text(group.tier.label)
                            .font(.headline)
                        Spacer()
                        Text(group.totalSize.formattedBytes)
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                            .monospacedDigit()
                    }
                    .padding(.vertical, 2)
                }
            }
        }
        .listStyle(.inset)
        .alternatingRowBackgrounds(.disabled)
        // `hard` rather than `soft`: this is a dense list of figures under a floating glass
        // toolbar, and the crisper boundary is the macOS-leaning choice for text and controls
        // that scroll beneath one.
        .scrollEdgeEffectStyle(.hard, for: .top)
    }

    private func toggle(_ id: String) {
        if expanded.contains(id) {
            expanded.remove(id)
        } else {
            expanded.insert(id)
        }
    }
}

/// Points at the Debloat window from the list people open to get space back.
private struct DebloatSuggestionRow: View {
    let bytes: UInt64
    let open: () -> Void

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: "apple.intelligence")
                .foregroundStyle(.purple)
                .frame(width: 20)

            VStack(alignment: .leading, spacing: 1) {
                Text("Apple Intelligence models")
                    .font(.callout.weight(.medium))
                Text("Turn off the features you don't use and delete their models. Every change can be undone.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
            }

            Spacer(minLength: 8)

            Text(bytes.formattedBytes)
                .font(.callout)
                .monospacedDigit()
                .foregroundStyle(.secondary)

            Button("Review…", action: open)
        }
        .padding(.vertical, 4)
    }
}

/// One collapsed family: what it is, how many, and what they come to together.
private struct ClusterRow: View {
    let cluster: RecommendationCluster
    @Bindable var model: AppModel
    let isExpanded: Bool
    let toggle: () -> Void

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: "chevron.right")
                .font(.caption2.weight(.semibold))
                .foregroundStyle(.secondary)
                .rotationEffect(.degrees(isExpanded ? 90 : 0))
                .frame(width: 10)

            Image(systemName: cluster.symbolName)
                .foregroundStyle(cluster.tier.tint)
                .frame(width: 20)

            VStack(alignment: .leading, spacing: 1) {
                Text(RecommendationText.sentenceCased(cluster.title))
                    .font(.callout.weight(.medium))
                    .lineLimit(1)
                // Names the biggest one rather than repeating the count. It is the member
                // worth looking at first, and it says what sort of place these came from
                // without opening the group.
                if let largest = cluster.largest, let label = cluster.largestLabel {
                    Text("largest \(largest.size.formattedBytes) in \(label)")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
            }
            .help(cluster.detail)

            Spacer(minLength: 8)

            Text(cluster.totalSize.formattedBytes)
                .font(.callout.weight(.medium))
                .monospacedDigit()

            Button {
                model.requestTrashing(of: cluster)
            } label: {
                Image(systemName: "trash")
            }
            .buttonStyle(.borderless)
            .disabled(!model.canPerformDestructiveActions)
            .help("Move all \(cluster.items.count) to Trash — undo with ⌘Z")
            .accessibilityLabel("Move all \(cluster.items.count) to Trash")
        }
        .padding(.vertical, 3)
        .contentShape(.rect)
        .onTapGesture(perform: toggle)
        .contextMenu {
            Button(isExpanded ? "Collapse" : "Expand", action: toggle)
            Divider()
            Button("Move All \(cluster.items.count) to Trash", role: .destructive) {
                model.requestTrashing(of: cluster)
            }
            .disabled(!model.canPerformDestructiveActions)
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel(
            "\(cluster.title), \(cluster.totalSize.formattedBytes). \(cluster.detail)")
        .accessibilityHint(isExpanded ? "Expanded" : "Collapsed. Click to see each one.")
    }
}

private struct RecommendationRow: View {
    let item: Recommendation
    @Bindable var model: AppModel
    let act: (Recommendation) -> Void
    /// Set when the row is a member of an expanded family, which indents it under its group.
    var nested = false

    var body: some View {
        HStack(spacing: 10) {
            // Every icon sits in one column: a single row reserves the chevron's width, and a
            // member of an open family lines its icon up under the family's title.
            Color.clear.frame(width: nested ? 40 : 10, height: 1)
            Image(systemName: item.symbolName)
                .foregroundStyle(tint)
                .frame(width: 20)

            VStack(alignment: .leading, spacing: 1) {
                Text(item.title)
                    .font(.callout.weight(.medium))
                    .lineLimit(1)
                // Location rather than the rationale: titles collide often, and the row
                // carries a destructive action, so the user needs to know *which* one.
                Text(PathText.pretty((item.path as NSString).deletingLastPathComponent))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.head)
            }
            .help(item.detail)

            Spacer(minLength: 8)

            Text(item.size.formattedBytes)
                .font(.callout)
                .monospacedDigit()
                .foregroundStyle(.secondary)

            // Always present rather than revealed on hover. A per-row hover `@State` meant
            // every pointer movement invalidated rows, which at this list size was a large
            // part of why the view became unusable.
            Button {
                act(item)
            } label: {
                Image(systemName: actionSymbol)
            }
            .buttonStyle(.borderless)
            .disabled(!model.canPerformDestructiveActions)
            .help(actionHelp)
            .accessibilityLabel("\(actionTitle), \(item.title)")
        }
        .padding(.vertical, 2)
        .contentShape(.rect)
        .contextMenu {
            Button("Show in Finder") {
                NSWorkspace.shared.activateFileViewerSelecting([
                    URL(fileURLWithPath: item.path)
                ])
            }
            Button("Copy Path") {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(item.path, forType: .string)
            }
            Divider()
            Button(actionTitle, role: .destructive) { act(item) }
                .disabled(!model.canPerformDestructiveActions)
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel(
            "\(item.title) in \(PathText.pretty(item.path)), \(item.size.formattedBytes). \(item.detail)")
    }

    /// The row's button describes what it actually does.
    ///
    /// Emptying the Trash is neither a move nor reversible, and labelling it "Move to Trash —
    /// undo with ⌘Z" promised both. It also promised something impossible: the Trash cannot
    /// be moved into itself, which is exactly what the row used to attempt.
    private var actionTitle: String {
        switch item.action {
        case .moveToTrash: return item.tier == .review ? "Move to Trash…" : "Move to Trash"
        case .emptyTrash: return "Empty the Trash…"
        }
    }

    private var actionSymbol: String {
        switch item.action {
        case .moveToTrash: return "trash"
        case .emptyTrash: return "trash.slash"
        }
    }

    private var actionHelp: String {
        switch item.action {
        case .moveToTrash: return "Move to Trash — undo with ⌘Z"
        case .emptyTrash: return "Delete everything in the Trash for good — this cannot be undone"
        }
    }

    private var tint: Color { item.tier.tint }
}

extension Recommendation.Tier {
    /// One colour per tier, shared by single rows and collapsed families so a group never
    /// reads as safer than its members.
    var tint: Color {
        switch self {
        case .safe: return .green
        case .review: return .orange
        case .informational: return .secondary
        }
    }
}

enum RecommendationText {
    /// Family names are written for use mid-sentence ("rebuildable app caches across 3 apps").
    /// As a row title the first letter is capitalised, unless the first word is a literal
    /// name such as `node_modules` or `.venv`, which keeps its spelling.
    static func sentenceCased(_ text: String) -> String {
        guard let first = text.first, first.isLowercase else { return text }
        let firstWord = text.prefix { $0 != " " }
        if firstWord.contains("_") || firstWord.contains(".") { return text }
        return first.uppercased() + text.dropFirst()
    }
}

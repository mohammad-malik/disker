import AppKit
import DiskerCore
import SwiftUI

/// One row of the review outline: a section, a path, or something Mole runs as a command.
struct ReviewNode: Identifiable, Hashable {
    enum Kind: Hashable {
        case section
        case path
        /// Counted inside a parent row above it; shown, never added again.
        case counted
        /// Not a path Mole lists, e.g. "npm cache · would clean" or emptying the Trash.
        case action
        /// One of Mole's own rows, for a section its file list has no paths for.
        case item
        /// Mentioned by Mole and left alone.
        case info
    }

    let id: String
    let kind: Kind
    let title: String
    let subtitle: String?
    let size: UInt64?
    let path: String?
    let isProtected: Bool
    var children: [ReviewNode]?

    var canProtect: Bool { path != nil && !isProtected && kind != .section && kind != .info }
}

/// The Review step: what Mole would remove, grouped the way Mole groups it, with a way to
/// protect anything that should stay.
struct CleanUpReview: View {
    @Bindable var model: AppModel
    @Bindable var cleanUp: CleanUpModel
    let preview: MolePreview

    @State private var selection: Set<ReviewNode.ID> = []

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        Group {
            if preview.isEmpty && preview.paths.isEmpty {
                ScrollView {
                    VStack(spacing: 16) {
                        summaryCard
                        ContentUnavailableView {
                            Label("Nothing to remove", systemImage: "checkmark.circle")
                        } description: {
                            Text(emptyMessage)
                        }
                    }
                    .cleanUpColumn()
                }
            } else if preview.operation == .optimize {
                OptimizeChecklist(categories: preview.categories) { summaryCard }
            } else {
                list
            }
        }
        // The actions float on glass over the list's end, with the scroll edge effect
        // between them and the rows passing underneath.
        .safeAreaBar(edge: .bottom) { footer }
    }

    // MARK: - Summary

    /// Bytes Mole will now leave alone, by the same rule Mole applies (a parent of a
    /// protected path is kept whole).
    private var protectedBytes: UInt64 {
        ReviewNodeBuilder.protectedBytes(in: preview, matcher: cleanUp.whitelistMatcher)
    }

    /// Whether anything is left for the run to do once protected rows are taken out.
    private var hasWorkLeft: Bool {
        let matcher = cleanUp.whitelistMatcher
        let openPaths = preview.paths.contains { $0.coveredBy == nil && matcher?.protects($0.path) != true }
        if preview.operation == .purge { return openPaths }
        return openPaths || effectiveBytes > 0
            || nodes.contains { $0.children?.contains { $0.kind == .action && !$0.isProtected } == true }
    }

    private var effectiveBytes: UInt64 {
        let total = preview.reclaimableBytes
        return total > protectedBytes ? total - protectedBytes : 0
    }

    private var headline: String {
        switch preview.operation {
        case .clean, .purge:
            let lowerBound = preview.summary?.isLowerBound == true ? "at least " : ""
            return "\(lowerBound)\(effectiveBytes.formattedBytes) can be removed"
        case .installer:
            return "\(preview.paths.count) installers, \(preview.paths.reduce(UInt64(0)) { $0 &+ ($1.size ?? 0) }.formattedBytes)"
        case .uninstall:
            let removed = preview.paths.filter { $0.section.lowercased().contains("removed") }
            let bytes = removed.reduce(UInt64(0)) { $0 &+ ($1.size ?? 0) }
            return "Removes \(removed.count) items, \(bytes.formattedBytes)"
        case .optimize:
            let count = preview.categories.reduce(0) { $0 + $1.items.count }
            return "\(count) checks in \(preview.categories.count) areas"
        }
    }

    private var detailLine: String {
        var parts: [String] = []
        if preview.operation == .clean || preview.operation == .purge {
            parts.append("\(preview.itemCount) items")
        }
        if protectedBytes > 0 { parts.append("\(protectedBytes.formattedBytes) now protected") }
        parts.append("Previewed \(preview.takenAt.formatted(date: .omitted, time: .shortened))")
        return parts.joined(separator: " · ")
    }

    /// The big figure on its own, with "at least" kept honest beside it.
    private var heroFigure: (prefix: String?, figure: String, suffix: String)? {
        switch preview.operation {
        case .clean, .purge:
            return (
                preview.summary?.isLowerBound == true ? "At least" : nil,
                effectiveBytes.formattedBytes, "can be removed")
        case .installer:
            return (nil, preview.paths.reduce(UInt64(0)) { $0 &+ ($1.size ?? 0) }.formattedBytes,
                "in \(preview.paths.count) installers")
        case .uninstall:
            let removed = preview.paths.filter { $0.section.lowercased().contains("removed") }
            let bytes = removed.reduce(UInt64(0)) { $0 &+ ($1.size ?? 0) }
            return (nil, bytes.formattedBytes, "in \(removed.count) items would be removed")
        case .optimize:
            return nil
        }
    }

    /// Where the bytes are, one segment per category, in the chart's colours.
    private var segments: [SizeSegment] {
        switch preview.operation {
        case .clean, .uninstall:
            var list = nodes
                .filter { $0.kind == .section && $0.id != "section|not-removed" }
                .filter { preview.operation != .uninstall || $0.title.lowercased().contains("removed") }
                .map { node in
                    SizeSegment(
                        id: node.id, title: node.title, bytes: node.size ?? 0,
                        color: CleanUpSectionStyle.look(for: node.title).color)
                }
            if preview.operation == .clean, protectedBytes > 0 {
                list.append(SizeSegment(id: "protected", title: "Protected", bytes: protectedBytes, color: .gray.opacity(0.55)))
            }
            return list
        case .purge:
            // Grouped by kind of build folder, which is what people recognise.
            let palette: [Color] = [
                StorageCategory.developer.color, StorageCategory.users.color,
                StorageCategory.applications.color, StorageCategory.media.color,
                StorageCategory.documents.color, StorageCategory.system.color,
            ]
            let matcher = cleanUp.whitelistMatcher
            let groups = Dictionary(
                grouping: preview.paths.filter { $0.coveredBy == nil && matcher?.protects($0.path) != true },
                by: { ($0.path as NSString).lastPathComponent })
            let sorted = groups
                .map { ($0.key, $0.value.reduce(UInt64(0)) { $0 &+ ($1.size ?? 0) }) }
                .sorted { $0.1 > $1.1 }
            var list = sorted.prefix(5).enumerated().map { index, group in
                SizeSegment(id: group.0, title: group.0, bytes: group.1, color: palette[index % palette.count])
            }
            let rest = sorted.dropFirst(5).reduce(UInt64(0)) { $0 &+ $1.1 }
            if rest > 0 {
                list.append(SizeSegment(id: "other", title: "Other", bytes: rest, color: StorageCategory.other.color))
            }
            if protectedBytes > 0 {
                list.append(SizeSegment(id: "protected", title: "Protected", bytes: protectedBytes, color: .gray.opacity(0.55)))
            }
            return list
        case .installer, .optimize:
            return []
        }
    }

    /// The hero: the reclaimable figure, how it was found, and where it is.
    private var summaryCard: some View {
        CleanUpCard {
            VStack(alignment: .leading, spacing: 12) {
                VStack(alignment: .leading, spacing: 4) {
                    if let hero = heroFigure {
                        if let prefix = hero.prefix {
                            Text(prefix)
                                .font(.headline)
                                .foregroundStyle(.secondary)
                        }
                        HStack(alignment: .firstTextBaseline, spacing: 8) {
                            Text(hero.figure)
                                .font(.system(size: 40, weight: .bold))
                                .contentTransition(.numericText())
                            Text(hero.suffix)
                                .font(.title3)
                                .foregroundStyle(.secondary)
                        }
                        .monospacedDigit()
                        .accessibilityElement(children: .combine)
                        .accessibilityAddTraits(.isHeader)
                    } else {
                        Text(headline)
                            .font(.title.weight(.bold))
                            .monospacedDigit()
                            .accessibilityAddTraits(.isHeader)
                    }
                    Text(detailLine)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                }
                .animation(reduceMotion ? nil : .smooth, value: effectiveBytes)

                if !segments.isEmpty {
                    SizeBreakdownBar(segments: segments)
                }

                let notes = noteViews
                if cleanUp.whitelistProblem != nil || !preview.notes.isEmpty {
                    Divider()
                    VStack(alignment: .leading, spacing: 6) {
                        if let problem = cleanUp.whitelistProblem {
                            CleanUpNote(problem, symbol: "exclamationmark.triangle.fill", tint: .orange)
                        }
                        notes
                    }
                }
            }
        }
        .accessibilityElement(children: .contain)
    }

    private var noteViews: some View {
        ForEach(Array(preview.notes.enumerated()), id: \.offset) { _, note in
            noteRow(note)
        }
    }

    @ViewBuilder
    private func noteRow(_ note: MoleNote) -> some View {
        switch note {
        case .adminStepsSkipped where preview.operation == .clean:
            CleanUpNote(
                text: "System caches aren't included. They need an administrator password.",
                symbol: "lock.shield"
            ) {
                Button("Clean in Terminal Instead…") { cleanUp.requestHandoff() }
                    .buttonStyle(.link)
                    .disabled(cleanUp.handoffPreview == nil)
            }
            .help("This preview leaves out system caches, which need an administrator password. "
                + "Mole includes them only if an administrator session is already active.")
        case .adminStepsSkipped:
            CleanUpNote(
                "Most of these need your administrator password, which Mole asks for in Terminal.",
                symbol: "lock.shield")
        case .emptiesTrash(let items):
            CleanUpNote(
                items.map { "Empties the Trash (\($0) items). Protect the Trash row to keep it." }
                    ?? "Empties the Trash. Protect the Trash row to keep it.",
                symbol: "trash", tint: .orange)
        case .partialList(let shown, let total):
            CleanUpNote(
                "Mole listed \(shown) of \(total) installers here. Terminal shows them all.",
                symbol: "list.bullet")
        }
    }

    private var emptyMessage: String {
        switch preview.operation {
        case .clean: return "Mole found no caches or logs worth removing right now."
        case .purge: return "Mole found no build folders in your project folders. Add folders in Mole Settings > Project Folders."
        case .installer: return "Mole found no installers you've already used."
        case .uninstall: return "Mole found nothing to remove for these apps."
        case .optimize: return "Mole has nothing to optimize."
        }
    }

    // MARK: - Table

    private var nodes: [ReviewNode] {
        ReviewNodeBuilder.nodes(for: preview, matcher: cleanUp.whitelistMatcher)
    }

    private var listTitle: String {
        switch preview.operation {
        case .clean: return "Categories"
        case .purge: return "Build folders"
        case .installer: return "Installers"
        case .uninstall: return "What Mole would do"
        case .optimize: return ""
        }
    }

    /// The categories as an inset list with native disclosure, selection, keyboard
    /// navigation and context menus. The summary rides along as its first row so it scrolls
    /// with the rows, under the floating switcher.
    private var list: some View {
        List(selection: $selection) {
            summaryCard
                .listRowInsets(EdgeInsets(top: 4, leading: 0, bottom: 12, trailing: 0))
                .listRowSeparator(.hidden)
                .selectionDisabled()

            Section {
                OutlineGroup(nodes, children: \.children) { node in
                    row(node)
                        .tag(node.id)
                }
            } header: {
                Text(listTitle)
            } footer: {
                if preview.operation.honoursWhitelist, !preview.paths.isEmpty {
                    Label(
                        "Select a row and choose Protect to keep it. Mole skips protected locations every time it runs.",
                        systemImage: "lock")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .padding(.top, 6)
                }
            }
        }
        .listStyle(.inset)
        .scrollContentBackground(.hidden)
        .scrollEdgeEffectStyle(.hard, for: .vertical)
        .contextMenu(forSelectionType: ReviewNode.ID.self) { ids in
            contextMenu(for: ids)
        } primaryAction: { ids in
            if let node = find(ids.first), let path = node.path, FileManager.default.fileExists(atPath: path) {
                NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: path)])
            }
        }
    }

    @ViewBuilder
    private func row(_ node: ReviewNode) -> some View {
        let dimmed = node.kind == .counted || node.kind == .info
        HStack(spacing: 10) {
            if node.kind == .section {
                CategoryBadge(look: CleanUpSectionStyle.look(for: node.title), size: 26)
            } else {
                icon(for: node)
            }
            VStack(alignment: .leading, spacing: 1) {
                Text(node.title)
                    .font(node.kind == .section ? .body.weight(.semibold) : .body)
                    .foregroundStyle(dimmed ? .secondary : .primary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                if let subtitle = node.subtitle {
                    Text(subtitle)
                        .font(node.kind == .section ? .callout : .caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
            }
            .layoutPriority(1)
            Spacer(minLength: 8)
            statusView(for: node)
            Text(node.size.map(\.formattedBytes) ?? "—")
                .font(node.kind == .section ? .body.weight(.medium) : .body)
                .monospacedDigit()
                .foregroundStyle(dimmed ? .tertiary : node.isProtected ? .secondary : .primary)
                .strikethrough(node.isProtected, color: .secondary)
                .frame(minWidth: 72, alignment: .trailing)
        }
        .padding(.vertical, node.kind == .section ? 5 : 2)
        // Separators start under the title, whatever the row puts beside it: a status label
        // would otherwise lend the row its own leading edge.
        .alignmentGuide(.listRowSeparatorLeading) { _ in 36 }
        // The outline's disclosure triangle sits on the label's first baseline; moving that
        // baseline to the row's middle centres it against a two-line row.
        .alignmentGuide(.firstTextBaseline) { $0[VerticalAlignment.center] + 4 }
        .help(node.path.map(PathText.pretty) ?? node.subtitle.map { "\(node.title) — \($0)" } ?? node.title)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(accessibilityLabel(for: node))
    }

    private func accessibilityLabel(for node: ReviewNode) -> String {
        var parts = [node.title]
        if let subtitle = node.subtitle { parts.append(subtitle) }
        let status = status(for: node)
        if !status.isEmpty { parts.append(status) }
        parts.append(node.size.map(\.formattedBytes) ?? "no size")
        return parts.joined(separator: ", ")
    }

    /// Only what is out of the ordinary gets a status: every row in the list is removed
    /// unless it says otherwise, and the summary already says so.
    @ViewBuilder
    private func statusView(for node: ReviewNode) -> some View {
        let text = status(for: node)
        if node.isProtected {
            Label("Protected", systemImage: "lock.fill")
                .font(.caption.weight(.medium))
                .foregroundStyle(.orange)
                .padding(.horizontal, 8)
                .padding(.vertical, 2)
                .background(.orange.opacity(0.15), in: .capsule)
        } else if !text.isEmpty, text != "Will be deleted" {
            Text(text)
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    @ViewBuilder
    private func icon(for node: ReviewNode) -> some View {
        let symbol: String = {
            if node.isProtected { return "lock.fill" }
            switch node.kind {
            case .section: return "folder"
            case .path, .counted: return node.path.map { ($0 as NSString).pathExtension.isEmpty } == false ? "doc" : "folder"
            case .action: return "gearshape"
            case .item: return "square.stack"
            case .info: return "info.circle"
            }
        }()
        Image(systemName: symbol)
            .foregroundStyle(node.isProtected ? AnyShapeStyle(.orange) : AnyShapeStyle(.secondary))
            .frame(width: 26)
            .accessibilityHidden(true)
    }

    private func status(for node: ReviewNode) -> String {
        if node.isProtected { return "Protected" }
        switch node.kind {
        case .section: return ""
        case .counted: return "Included above"
        case .info: return "Not removed"
        case .action: return "Mole runs this"
        case .item: return "Will be deleted"
        case .path:
            switch preview.operation {
            case .uninstall:
                return node.subtitle == "Personal data kept" ? "Will be kept" : "Will move to Trash"
            // Future tense: this is a preview, and nothing has gone yet.
            case .clean, .purge, .installer: return "Will be deleted"
            case .optimize: return ""
            }
        }
    }

    private func find(_ id: ReviewNode.ID?) -> ReviewNode? {
        guard let id else { return nil }
        func search(_ list: [ReviewNode]) -> ReviewNode? {
            for node in list {
                if node.id == id { return node }
                if let found = search(node.children ?? []) { return found }
            }
            return nil
        }
        return search(nodes)
    }

    @ViewBuilder
    private func contextMenu(for ids: Set<ReviewNode.ID>) -> some View {
        let chosen = ids.compactMap { find($0) }
        let paths = chosen.compactMap(\.path)
        if !paths.isEmpty {
            Button("Show in Finder") {
                let urls = paths.filter { FileManager.default.fileExists(atPath: $0) }
                    .map { URL(fileURLWithPath: $0) }
                NSWorkspace.shared.activateFileViewerSelecting(urls)
            }
            Button("Copy Path") {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(paths.joined(separator: "\n"), forType: .string)
            }
        }
        if preview.operation.honoursWhitelist {
            let protectable = chosen.filter(\.canProtect)
            let unprotectable = chosen.filter { $0.isProtected && $0.path != nil }
            if !protectable.isEmpty || !unprotectable.isEmpty { Divider() }
            if !protectable.isEmpty {
                Button(protectable.count == 1 ? "Protect" : "Protect \(protectable.count) Items") {
                    protect(protectable)
                }
            }
            if !unprotectable.isEmpty {
                Button("Stop Protecting") {
                    for node in unprotectable { if let path = node.path { cleanUp.unprotect(path) } }
                }
            }
        }
    }

    /// Rows this preview lists, so protecting them keeps the preview: it only shrinks what
    /// the run removes.
    private func protect(_ nodes: [ReviewNode]) {
        for node in nodes { if let path = node.path { cleanUp.protect(path, listedInPreview: true) } }
        selection = []
    }

    private var selectedProtectable: [ReviewNode] {
        selection.compactMap { find($0) }.filter(\.canProtect)
    }

    // MARK: - Footer

    private var footer: some View {
        GlassActionBar {
            Button("Preview Again") { cleanUp.preview() }
                .buttonStyle(.glass)
                .disabled(cleanUp.isBusy)
            if preview.operation == .uninstall {
                Button("Back to Apps") { cleanUp.reset() }
                    .buttonStyle(.glass)
            }
            if preview.operation.honoursWhitelist {
                let protectable = selectedProtectable
                Button {
                    protect(protectable)
                } label: {
                    Label(protectable.count > 1 ? "Protect \(protectable.count) Items" : "Protect", systemImage: "lock")
                }
                .buttonStyle(.glass)
                .disabled(protectable.isEmpty || cleanUp.whitelistMatcher == nil)
                .help("Keep the selected rows. Mole skips protected locations every time it runs.")
            }
            MoleLogPopoverButton(log: preview.log)
                .buttonStyle(.glass)
        } trailing: {
            if cleanUp.previewExpired {
                GlassStatusText(text: "This preview is over 15 minutes old.", symbol: "clock")
            } else if let blocker = cleanUp.reviewBlocker {
                GlassStatusText(text: blocker, symbol: "exclamationmark.triangle")
            }
            primaryAction
        }
    }

    @ViewBuilder
    private var primaryAction: some View {
        switch preview.operation {
        case .clean, .purge:
            Button(role: .destructive) {
                cleanUp.confirmingRun = true
            } label: {
                Text(preview.operation == .clean
                    ? "Clean \(effectiveBytes.formattedBytes)…"
                    : "Delete \(effectiveBytes.formattedBytes)…")
                    .monospacedDigit()
            }
            .buttonStyle(.glassProminent)
            // No Return shortcut: the confirmation's Delete Permanently answers Return too,
            // and two presses of one key must never be enough to delete for good.
            // Purge with empty folders included can be all zero bytes and still real work.
            .disabled(cleanUp.runnablePreview == nil || !hasWorkLeft || cleanUp.whitelistMatcher == nil)
        case .uninstall:
            Button("Uninstall in Terminal…") { cleanUp.requestHandoff() }
                .buttonStyle(.glassProminent)
                .keyboardShortcut(.defaultAction)
                .disabled(cleanUp.handoffPreview == nil)
        case .installer:
            Button("Show in Recommendations") { model.select(.recommendations) }
                .buttonStyle(.glass)
                .help("Disker's Recommendations can move installers to the Trash, so you can undo")
            Button("Choose in Terminal…") { cleanUp.requestHandoff() }
                .buttonStyle(.glassProminent)
                .keyboardShortcut(.defaultAction)
                .disabled(cleanUp.handoffPreview == nil)
        case .optimize:
            Button("Optimize in Terminal…") { cleanUp.requestHandoff() }
                .buttonStyle(.glassProminent)
                .keyboardShortcut(.defaultAction)
                .disabled(cleanUp.handoffPreview == nil)
        }
    }
}

/// Builds the review outline from a preview.
enum ReviewNodeBuilder {

    /// Bytes of listed paths Mole will now leave alone. Rows counted under a parent are part
    /// of the parent's figure, and protecting one keeps the whole parent, so only parents
    /// are summed.
    static func protectedBytes(in preview: MolePreview, matcher: MoleWhitelist?) -> UInt64 {
        guard let matcher else { return 0 }
        return preview.paths
            .filter { $0.coveredBy == nil && matcher.protects($0.path) }
            .reduce(UInt64(0)) { $0 &+ ($1.size ?? 0) }
    }

    static func nodes(for preview: MolePreview, matcher: MoleWhitelist?) -> [ReviewNode] {
        func isProtected(_ path: String) -> Bool {
            matcher?.protects(path) ?? false
        }

        func pathNode(_ entry: MolePathEntry, kind: ReviewNode.Kind, subtitle: String?) -> ReviewNode {
            ReviewNode(
                id: entry.id, kind: kind,
                title: (entry.path as NSString).lastPathComponent.isEmpty ? entry.path : (entry.path as NSString).lastPathComponent,
                subtitle: subtitle ?? PathText.pretty((entry.path as NSString).deletingLastPathComponent),
                size: entry.size, path: entry.path, isProtected: isProtected(entry.path), children: nil)
        }

        switch preview.operation {
        case .clean:
            return cleanNodes(preview, pathNode: pathNode, isProtected: isProtected)
        case .purge:
            return preview.paths
                .sorted { ($0.size ?? 0) > ($1.size ?? 0) }
                .map { pathNode($0, kind: .path, subtitle: nil) }
        case .installer:
            return preview.paths.map { entry in
                ReviewNode(
                    id: entry.id, kind: .path, title: entry.path, subtitle: entry.section,
                    size: entry.size, path: nil, isProtected: false, children: nil)
            }
        case .uninstall:
            let sections = Dictionary(grouping: preview.paths, by: \.section)
            return sections.keys.sorted { $0.contains("removed") && !$1.contains("removed") }.map { name in
                ReviewNode(
                    id: "section|" + name, kind: .section, title: name, subtitle: nil,
                    size: sections[name]?.reduce(UInt64(0)) { $0 &+ ($1.size ?? 0) },
                    path: nil, isProtected: false,
                    children: sections[name]?.map { entry in
                        ReviewNode(
                            id: entry.id, kind: .path, title: (entry.path as NSString).lastPathComponent,
                            subtitle: name, size: entry.size, path: entry.path, isProtected: false,
                            children: nil)
                    })
            }
        case .optimize:
            return []
        }
    }

    private static func cleanNodes(
        _ preview: MolePreview,
        pathNode: (MolePathEntry, ReviewNode.Kind, String?) -> ReviewNode,
        isProtected: (String) -> Bool
    ) -> [ReviewNode] {
        // Section order follows Mole's output, then any sections only the file list has.
        var order = preview.categories.map(\.name)
        for entry in preview.paths where !order.contains(entry.section) { order.append(entry.section) }

        let home = NSHomeDirectory()
        return order.compactMap { section in
            let entries = preview.paths.filter { $0.section == section }
            let category = preview.categories.first { $0.name == section }

            // Rows counted under a parent nest beneath it.
            var children: [ReviewNode] = []
            let parents = entries.filter { $0.coveredBy == nil }
            for parent in parents.sorted(by: { ($0.size ?? 0) > ($1.size ?? 0) }) {
                var node = pathNode(parent, .path, nil)
                let nested = entries.filter { $0.coveredBy == parent.path }
                if !nested.isEmpty {
                    node.children = nested.map { pathNode($0, .counted, nil) }
                }
                children.append(node)
            }
            // Counted under a parent listed in another section: shown here, not re-added.
            for orphan in entries where orphan.coveredBy != nil && !parents.contains(where: { $0.path == orphan.coveredBy }) {
                children.append(pathNode(orphan, .counted, "Included in \(PathText.pretty(orphan.coveredBy ?? ""))"))
            }
            // A section the file list has nothing for: Mole's own rows, so the table still
            // accounts for what Mole's total includes.
            if entries.isEmpty {
                for item in category?.items ?? [] where item.kind == .cleanable && !isAction(item) {
                    children.append(
                        ReviewNode(
                            id: "item|\(section)|\(item.id)", kind: .item, title: item.name,
                            subtitle: item.detail, size: item.size > 0 ? item.size : nil,
                            path: nil, isProtected: false, children: nil))
                }
            }
            // Commands Mole runs rather than paths it lists.
            for item in category?.items ?? [] where item.kind == .cleanable && isAction(item) {
                let isTrash = item.name == "Trash"
                let trashPath = home + "/.Trash"
                children.append(
                    ReviewNode(
                        id: "action|\(section)|\(item.name)", kind: .action, title: item.name,
                        subtitle: item.detail, size: item.size > 0 ? item.size : nil,
                        path: isTrash ? trashPath : nil,
                        isProtected: isTrash && isProtected(trashPath), children: nil))
            }
            guard !children.isEmpty else { return nil }

            // With listed paths, the section is what is left of them once protected ones are
            // taken out, down to zero. Only a section with no paths falls back to Mole's rows.
            let total = parents.filter { !isProtected($0.path) }.reduce(UInt64(0)) { $0 &+ ($1.size ?? 0) }
            let labels = category?.items.filter { $0.kind == .cleanable }.map(\.name).prefix(4)
                .joined(separator: ", ")
            let size: UInt64? = parents.isEmpty
                ? (category.map(\.totalSize).flatMap { $0 > 0 ? $0 : nil })
                : total
            return ReviewNode(
                id: "section|" + section, kind: .section, title: section,
                subtitle: labels?.isEmpty == false ? labels : "\(children.count) items",
                size: size, path: nil, isProtected: false,
                children: children)
        } + notRemovedNode(preview)
    }

    /// Rows without paths in the file list: "would clean", "would empty", "would free".
    private static func isAction(_ item: MoleItem) -> Bool {
        let detail = item.detail?.lowercased() ?? ""
        return item.name == "Trash" || detail.contains("would") || (item.size == 0 && item.detail == nil)
            || item.name.lowercased().contains("homebrew")
    }

    /// Things Mole mentions but leaves alone, gathered so they are visible without being
    /// mistaken for part of the cleanup.
    private static func notRemovedNode(_ preview: MolePreview) -> [ReviewNode] {
        let items = preview.categories.flatMap { category in
            category.items.filter { $0.kind != .cleanable }.map { (category.name, $0) }
        }
        guard !items.isEmpty else { return [] }
        return [
            ReviewNode(
                id: "section|not-removed", kind: .section, title: "Not removed",
                subtitle: "Mole mentions these but leaves them alone", size: nil, path: nil,
                isProtected: false,
                children: items.map { section, item in
                    ReviewNode(
                        id: "info|\(section)|\(item.id)", kind: .info, title: item.name,
                        subtitle: item.detail.map { "\(section) — \($0)" } ?? section,
                        size: item.size > 0 ? item.size : nil, path: nil, isProtected: false,
                        children: nil)
                })
        ]
    }
}

/// Optimize's preview as a checklist: what Mole would change, and what needs attention.
private struct OptimizeChecklist<Header: View>: View {
    let categories: [MoleCategory]
    @ViewBuilder var header: Header

    var body: some View {
        List {
            header
                .listRowInsets(EdgeInsets(top: 4, leading: 0, bottom: 12, trailing: 0))
                .listRowSeparator(.hidden)
            ForEach(categories) { category in
                Section(category.name) {
                    ForEach(category.items) { item in
                        HStack(spacing: 10) {
                            Image(systemName: item.kind == .review ? "exclamationmark.triangle.fill" : "checkmark.circle.fill")
                                .foregroundStyle(item.kind == .review ? .orange : .green)
                                .imageScale(.large)
                                .accessibilityHidden(true)
                            VStack(alignment: .leading, spacing: 1) {
                                Text(item.name)
                                if let detail = item.detail {
                                    Text(detail).font(.caption).foregroundStyle(.secondary)
                                }
                            }
                        }
                        .padding(.vertical, 2)
                        .accessibilityElement(children: .combine)
                        .accessibilityHint(item.kind == .review ? "Needs attention" : "")
                    }
                }
            }
        }
        .listStyle(.inset)
        .scrollContentBackground(.hidden)
    }
}

/// "Show Details" as a popover from the footer, so the raw log never takes over the page.
struct MoleLogPopoverButton: View {
    let log: String
    @State private var isShown = false

    var body: some View {
        Button {
            isShown.toggle()
        } label: {
            Label("Show Details", systemImage: "text.alignleft")
        }
            .popover(isPresented: $isShown, arrowEdge: .top) {
                ScrollView {
                    Text(log.isEmpty ? "Mole hasn't printed anything." : log)
                        .font(.system(.caption, design: .monospaced))
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(12)
                }
                .frame(width: 560, height: 360)
            }
            .help("Mole's own output, with colours removed")
    }
}

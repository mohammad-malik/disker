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
    }

    let id: String
    let kind: Kind
    let title: String
    let subtitle: String?
    let size: UInt64?
    let path: String?
    let isProtected: Bool
    var children: [ReviewNode]?

    var canProtect: Bool { path != nil && !isProtected && kind != .section }
}

/// The Review step: what Mole would remove, grouped the way Mole groups it, with a way to
/// protect anything that should stay.
struct CleanUpReview: View {
    @Bindable var model: AppModel
    @Bindable var cleanUp: CleanUpModel
    let preview: MolePreview

    @State private var selection: Set<ReviewNode.ID> = []

    var body: some View {
        VStack(spacing: 0) {
            summaryHeader
                .padding(.horizontal, 20)
                .padding(.vertical, 14)
            Divider()
            if preview.isEmpty && preview.paths.isEmpty {
                ContentUnavailableView {
                    Label("Nothing to remove", systemImage: "checkmark.circle")
                } description: {
                    Text(emptyMessage)
                }
            } else if preview.operation == .optimize {
                OptimizeChecklist(categories: preview.categories)
            } else {
                table
            }
            Divider()
            footer
                .padding(.horizontal, 20)
                .padding(.vertical, 12)
        }
    }

    // MARK: - Summary

    private var protectedBytes: UInt64 {
        preview.paths
            .filter { $0.coveredBy == nil && MoleConfigFile.matches(path: $0.path, entries: cleanUp.whitelist) }
            .reduce(UInt64(0)) { $0 &+ ($1.size ?? 0) }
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

    private var summaryHeader: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(headline)
                        .font(.title3.weight(.semibold))
                        .monospacedDigit()
                    Text(detailLine)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                }
                Spacer()
            }
            ForEach(Array(preview.notes.enumerated()), id: \.offset) { _, note in
                noteRow(note)
            }
            if preview.operation.honoursWhitelist, !preview.paths.isEmpty {
                Label(
                    "Right-click a row and choose Protect to keep it. Mole skips protected locations every time it runs.",
                    systemImage: "lock")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
        }
        .accessibilityElement(children: .contain)
    }

    @ViewBuilder
    private func noteRow(_ note: MoleNote) -> some View {
        switch note {
        case .adminStepsSkipped where preview.operation == .clean:
            HStack(spacing: 6) {
                Label(
                    "System caches need an administrator password, so they're skipped here.",
                    systemImage: "lock.shield")
                Button("Clean in Terminal Instead…") { cleanUp.confirmingHandoff = true }
                    .buttonStyle(.link)
            }
            .font(.callout)
            .foregroundStyle(.secondary)
        case .adminStepsSkipped:
            Label(
                "Most of these need your administrator password, which Mole asks for in Terminal.",
                systemImage: "lock.shield")
                .font(.callout)
                .foregroundStyle(.secondary)
        case .emptiesTrash(let items):
            Label(
                items.map { "Empties the Trash (\($0) items). Protect the Trash row to keep it." }
                    ?? "Empties the Trash. Protect the Trash row to keep it.",
                systemImage: "trash")
                .font(.callout)
                .foregroundStyle(.orange)
        case .partialList(let shown, let total):
            Label(
                "Mole listed \(shown) of \(total) installers here. Terminal shows them all.",
                systemImage: "list.bullet")
                .font(.callout)
                .foregroundStyle(.secondary)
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
        ReviewNodeBuilder.nodes(for: preview, whitelist: cleanUp.whitelist)
    }

    private var table: some View {
        Table(nodes, children: \.children, selection: $selection) {
            TableColumn("Name") { node in
                HStack(spacing: 8) {
                    icon(for: node)
                    VStack(alignment: .leading, spacing: 1) {
                        Text(node.title)
                            .fontWeight(node.kind == .section ? .semibold : .regular)
                            .lineLimit(1)
                            .truncationMode(.middle)
                        if let subtitle = node.subtitle {
                            Text(subtitle)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                                .truncationMode(.middle)
                        }
                    }
                }
                .help(node.path.map(PathText.pretty) ?? node.title)
            }
            TableColumn("Status") { node in
                Text(status(for: node))
                    .foregroundStyle(node.isProtected ? AnyShapeStyle(.orange) : AnyShapeStyle(.secondary))
            }
            .width(min: 130, ideal: 140, max: 180)
            TableColumn("Size") { node in
                Text(node.size.map(\.formattedBytes) ?? "—")
                    .monospacedDigit()
                    .foregroundStyle(node.kind == .counted ? .tertiary : .primary)
                    .frame(maxWidth: .infinity, alignment: .trailing)
            }
            .width(min: 70, ideal: 90, max: 120)
        }
        .contextMenu(forSelectionType: ReviewNode.ID.self) { ids in
            contextMenu(for: ids)
        } primaryAction: { ids in
            if let node = find(ids.first), let path = node.path, FileManager.default.fileExists(atPath: path) {
                NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: path)])
            }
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
            }
        }()
        Image(systemName: symbol)
            .foregroundStyle(node.isProtected ? AnyShapeStyle(.orange) : AnyShapeStyle(.secondary))
            .frame(width: 16)
            .accessibilityHidden(true)
    }

    private func status(for node: ReviewNode) -> String {
        if node.isProtected { return "Protected" }
        switch node.kind {
        case .section: return ""
        case .counted: return "Included above"
        case .action: return "Mole runs this"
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
                    for node in protectable { if let path = node.path { cleanUp.protect(path) } }
                }
            }
            if !unprotectable.isEmpty {
                Button("Stop Protecting") {
                    for node in unprotectable { if let path = node.path { cleanUp.unprotect(path) } }
                }
            }
        }
    }

    // MARK: - Footer

    private var footer: some View {
        HStack(spacing: 10) {
            Button("Preview Again") { cleanUp.preview() }
            if preview.operation == .uninstall {
                Button("Back to Apps") { cleanUp.reset() }
            }
            MoleLogPopoverButton(log: preview.log)
            Spacer()
            if cleanUp.previewExpired {
                Text("This preview is over 15 minutes old.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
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
            .buttonStyle(.borderedProminent)
            .controlSize(.large)
            .keyboardShortcut(.defaultAction)
            .disabled(cleanUp.runnablePreview == nil || effectiveBytes == 0)
        case .uninstall:
            Button("Uninstall in Terminal…") { cleanUp.confirmingHandoff = true }
                .buttonStyle(.borderedProminent)
                .controlSize(.large)
                .keyboardShortcut(.defaultAction)
        case .installer:
            Button("Show in Recommendations") { model.select(.recommendations) }
                .help("Disker's Recommendations can move installers to the Trash, so you can undo")
            Button("Choose in Terminal…") { cleanUp.confirmingHandoff = true }
                .buttonStyle(.borderedProminent)
                .controlSize(.large)
                .keyboardShortcut(.defaultAction)
                .disabled(preview.paths.isEmpty)
        case .optimize:
            Button("Optimize in Terminal…") { cleanUp.confirmingHandoff = true }
                .buttonStyle(.borderedProminent)
                .controlSize(.large)
                .keyboardShortcut(.defaultAction)
        }
    }
}

/// Builds the review outline from a preview.
enum ReviewNodeBuilder {

    static func nodes(for preview: MolePreview, whitelist: [String]) -> [ReviewNode] {
        func isProtected(_ path: String) -> Bool {
            MoleConfigFile.matches(path: path, entries: whitelist)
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

            let total = parents.filter { !isProtected($0.path) }.reduce(UInt64(0)) { $0 &+ ($1.size ?? 0) }
            let labels = category?.items.filter { $0.kind == .cleanable }.map(\.name).prefix(4)
                .joined(separator: ", ")
            return ReviewNode(
                id: "section|" + section, kind: .section, title: section,
                subtitle: labels?.isEmpty == false ? labels : "\(children.count) items",
                size: total > 0 ? total : category?.totalSize, path: nil, isProtected: false,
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
                        id: "info|\(section)|\(item.id)", kind: .counted, title: item.name,
                        subtitle: item.detail.map { "\(section) — \($0)" } ?? section,
                        size: item.size > 0 ? item.size : nil, path: nil, isProtected: false,
                        children: nil)
                })
        ]
    }
}

/// Optimize's preview as a checklist: what Mole would change, and what needs attention.
private struct OptimizeChecklist: View {
    let categories: [MoleCategory]

    var body: some View {
        List {
            ForEach(categories) { category in
                Section(category.name) {
                    ForEach(category.items) { item in
                        Label {
                            VStack(alignment: .leading, spacing: 1) {
                                Text(item.name)
                                if let detail = item.detail {
                                    Text(detail).font(.caption).foregroundStyle(.secondary)
                                }
                            }
                        } icon: {
                            Image(systemName: item.kind == .review ? "exclamationmark.triangle" : "checkmark.circle")
                                .foregroundStyle(item.kind == .review ? .orange : .green)
                        }
                    }
                }
            }
        }
        .listStyle(.inset)
    }
}

/// "Show Details" as a popover from the footer, so the raw log never takes over the page.
struct MoleLogPopoverButton: View {
    let log: String
    @State private var isShown = false

    var body: some View {
        Button("Show Details") { isShown.toggle() }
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

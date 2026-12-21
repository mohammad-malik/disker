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
    /// Uninstall: which part of Mole's plan the row comes from.
    var section: String? = nil
    /// Uninstall: the app a section stands for, for its icon.
    var appPath: String? = nil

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
                OptimizeChecklist(categories: preview.categories, adminTasks: adminTasks) { summaryCard }
            } else if preview.operation == .installer {
                InstallerChecklist(cleanUp: cleanUp, entries: preview.paths) { summaryCard }
            } else {
                list
            }
        }
        // The actions float on glass over the list's end, with the scroll edge effect
        // between them and the rows passing underneath.
        .safeAreaBar(edge: .bottom) { footer }
        .onAppear {
            if preview.operation == .uninstall { cleanUp.refreshRunningApps() }
        }
    }

    // MARK: - Summary

    /// Optimize: the steps that need an administrator, and the Mole tasks they belong to.
    private var adminSteps: [AdminStep] { OptimizeAdminSteps.steps(in: preview.categories) }
    private var adminTasks: Set<String> { OptimizeAdminSteps.tasks(for: adminSteps) }

    /// Installers: what is ticked, from what the preview listed.
    private var selectedInstallers: [MolePathEntry] {
        preview.paths.filter { cleanUp.installerSelection.contains($0.path) }
    }

    private var selectedInstallerBytes: UInt64 {
        selectedInstallers.reduce(UInt64(0)) { $0 &+ ($1.size ?? 0) }
    }

    /// Uninstall: the rows that go, and the ones among them that need an administrator.
    private var uninstallRemovals: [MolePathEntry] {
        preview.paths.filter(MolePreview.isUninstallRemoval)
    }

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
            return "\(selectedInstallers.count) of \(preview.paths.count) installers selected"
        case .uninstall:
            let bytes = uninstallRemovals.reduce(UInt64(0)) { $0 &+ ($1.size ?? 0) }
            return "Removes \(uninstallRemovals.count) items, \(bytes.formattedBytes)"
        case .optimize:
            // Mole's own count, from its preview's closing banner.
            if let line = MoleOutputParser.optimizeSummary(in: preview.log).first(where: { $0.hasPrefix("Would apply") }) {
                return line.replacingOccurrences(of: "Would apply", with: "Applies")
            }
            return "Checks \(preview.categories.count) areas"
        }
    }

    private var detailLine: String {
        var parts: [String] = []
        if preview.operation == .clean || preview.operation == .purge {
            parts.append("\(preview.itemCount) items")
        }
        if preview.operation == .installer {
            parts.append("\(selectedInstallers.count) of \(preview.paths.count) selected")
        }
        if preview.operation == .uninstall {
            let apps = Set(uninstallRemovals.compactMap(\.group)).count
            parts.append(apps == 1 ? "1 app" : "\(apps) apps")
        }
        if preview.operation == .optimize {
            parts.append("\(preview.categories.count) areas checked")
            let attention = preview.categories.flatMap(\.items).filter { $0.kind == .review }.count
            if attention > 0 { parts.append("\(attention) need your attention") }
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
            return (nil, selectedInstallerBytes.formattedBytes, "selected to move to the Trash")
        case .uninstall:
            let bytes = uninstallRemovals.reduce(UInt64(0)) { $0 &+ ($1.size ?? 0) }
            return (nil, bytes.formattedBytes, "moves to the Trash")
        case .optimize:
            return nil
        }
    }

    /// Where the bytes are, one segment per category, in the chart's colours.
    private var segments: [SizeSegment] {
        switch preview.operation {
        case .uninstall:
            // One segment per app, sized by what goes with it.
            let palette: [Color] = [
                StorageCategory.applications.color, StorageCategory.developer.color,
                StorageCategory.media.color, StorageCategory.documents.color,
                StorageCategory.users.color, StorageCategory.system.color,
            ]
            let groups = Dictionary(grouping: uninstallRemovals, by: { $0.group ?? "Other" })
            return groups
                .map { ($0.key, $0.value.reduce(UInt64(0)) { $0 &+ ($1.size ?? 0) }) }
                .sorted { $0.1 > $1.1 }
                .enumerated()
                .map { index, group in
                    SizeSegment(id: group.0, title: group.0, bytes: group.1, color: palette[index % palette.count])
                }
        case .clean:
            var list = nodes
                .filter { $0.kind == .section && $0.id != "section|not-removed" }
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
                let toolNotes = self.toolNotes
                if cleanUp.whitelistProblem != nil || !preview.notes.isEmpty || !toolNotes.isEmpty {
                    Divider()
                    VStack(alignment: .leading, spacing: 6) {
                        if let problem = cleanUp.whitelistProblem {
                            CleanUpNote(problem, symbol: "exclamationmark.triangle.fill", tint: .orange)
                        }
                        notes
                        ForEach(toolNotes, id: \.text) { note in
                            CleanUpNote(note.text, symbol: note.symbol, tint: note.tint)
                        }
                    }
                }
            }
        }
        .accessibilityElement(children: .contain)
    }

    /// What the user should know about how this tool finishes, in one line each.
    private var toolNotes: [(text: String, symbol: String, tint: Color?)] {
        switch preview.operation {
        case .installer:
            return [("Selected installers move to the Trash, so you can put them back.", "trash", nil)]
        case .uninstall:
            var notes: [(String, String, Color?)] = [
                ("The apps and their files move to the Trash. Personal data Mole keeps stays where it is.", "trash", nil)
            ]
            let system = uninstallRemovals.filter { $0.section == MolePreview.UninstallSection.system }.count
            if system > 0 {
                notes.append((
                    system == 1
                        ? "1 file belongs to the system. macOS asks for an administrator password to move it."
                        : "\(system) files belong to the system. macOS asks for an administrator password to move them.",
                    "lock.shield", nil))
            }
            if cleanUp.selectedApps.contains(where: \.isHomebrew) {
                notes.append(("Homebrew is told the app is gone, so it doesn't install it again.", "mug", nil))
            }
            return notes
        case .optimize:
            let steps = adminSteps
            guard !steps.isEmpty else { return [] }
            let list = steps.map(\.phrase).formatted(.list(type: .and))
            return [(
                "To \(list), macOS asks for an administrator password. Cancel it and the rest still runs.",
                "lock.shield", nil)]
        case .clean, .purge:
            return []
        }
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
            EmptyView()
        case .emptiesTrash(let items):
            CleanUpNote(
                items.map { "Empties the Trash (\($0) items). Protect the Trash row to keep it." }
                    ?? "Empties the Trash. Protect the Trash row to keep it.",
                symbol: "trash", tint: .orange)
        }
    }

    private var emptyMessage: String {
        switch preview.operation {
        case .clean: return "Mole found no caches or logs worth removing right now."
        case .purge: return "Mole found no build folders in your project folders. Add folders in Mole Settings > Project Folders."
        case .installer: return "No disk images, packages or installer archives were found in Downloads, Desktop, Documents or the other places Mole looks."
        case .uninstall: return "Mole found nothing to remove for these apps."
        case .optimize: return "Mole has nothing to optimize."
        }
    }

    // MARK: - Table

    private var nodes: [ReviewNode] {
        // Uninstall sections carry the app's icon, found by the name Mole's plan uses.
        let appPaths = Dictionary(
            cleanUp.selectedApps.map { ($0.name, $0.path) }, uniquingKeysWith: { first, _ in first })
        return ReviewNodeBuilder.nodes(for: preview, matcher: cleanUp.whitelistMatcher, appPaths: appPaths)
    }

    private var listTitle: String {
        switch preview.operation {
        case .clean: return "Categories"
        case .purge: return "Build folders"
        case .installer: return "Installers"
        case .uninstall: return "What happens to each app"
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

            if preview.operation == .uninstall {
                // One open section per app, so what goes with each is in view without
                // expanding anything.
                ForEach(nodes) { node in
                    Section {
                        ForEach(node.children ?? []) { child in
                            row(child)
                                .tag(child.id)
                        }
                    } header: {
                        row(node)
                            .padding(.top, 6)
                    }
                }
            } else {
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
            if node.kind == .section, let app = node.appPath {
                Image(nsImage: AppIconCache.icon(for: app))
                    .resizable()
                    .frame(width: 26, height: 26)
                    .accessibilityHidden(true)
            } else if node.kind == .section {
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
        } else if text == "Needs password" {
            Label(text, systemImage: "lock.shield")
                .font(.caption)
                .foregroundStyle(.secondary)
        } else if !text.isEmpty, text != "Will be deleted", text != "Moves to Trash" {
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
        case .info where preview.operation == .uninstall:
            return node.section == MolePreview.UninstallSection.reviewOnly ? "Left in place" : "Stays"
        case .info: return "Not removed"
        case .action: return "Mole runs this"
        case .item: return "Will be deleted"
        case .path:
            switch preview.operation {
            case .uninstall:
                switch node.section {
                case MolePreview.UninstallSection.kept: return "Stays"
                case MolePreview.UninstallSection.reviewOnly: return "Left in place"
                case MolePreview.UninstallSection.system: return "Needs password"
                default: return "Moves to Trash"
                }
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
                if !cleanUp.runningSelectedApps.isEmpty {
                    Button(cleanUp.runningSelectedApps.count == 1
                        ? "Quit \(cleanUp.runningSelectedApps[0])" : "Quit Apps"
                    ) { cleanUp.quitRunningSelectedApps() }
                        .buttonStyle(.glass)
                        .help("Asks the app to quit, the way the Dock does. It may ask you to save first.")
                }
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
        // No Return shortcut on any of these: the confirmation's own button answers Return
        // too, and two presses of one key must never be enough to remove anything.
        switch preview.operation {
        case .clean, .purge:
            Button(role: .destructive) {
                cleanUp.requestRun()
            } label: {
                Text(preview.operation == .clean
                    ? "Clean \(effectiveBytes.formattedBytes)…"
                    : "Delete \(effectiveBytes.formattedBytes)…")
                    .monospacedDigit()
            }
            .buttonStyle(.glassProminent)
            // Purge with empty folders included can be all zero bytes and still real work.
            .disabled(cleanUp.runnablePreview == nil || !hasWorkLeft || cleanUp.whitelistMatcher == nil)
        case .installer:
            Button(role: .destructive) {
                cleanUp.requestRun()
            } label: {
                Text("Move \(selectedInstallerBytes.formattedBytes) to Trash…")
                    .monospacedDigit()
            }
            .buttonStyle(.glassProminent)
            .disabled(cleanUp.runnablePreview == nil)
        case .uninstall:
            Button(role: .destructive) {
                cleanUp.requestRun()
            } label: {
                Text(cleanUp.selectedApps.count == 1
                    ? "Uninstall \(cleanUp.selectedApps[0].name)…"
                    : "Uninstall \(cleanUp.selectedApps.count) Apps…")
            }
            .buttonStyle(.glassProminent)
            .disabled(cleanUp.runnablePreview == nil)
        case .optimize:
            Button("Optimize…") { cleanUp.requestRun() }
                .buttonStyle(.glassProminent)
                .disabled(cleanUp.runnablePreview == nil)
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

    static func nodes(
        for preview: MolePreview, matcher: MoleWhitelist?, appPaths: [String: String] = [:]
    ) -> [ReviewNode] {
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
            // Shown by `InstallerChecklist`, not the outline.
            return []
        case .uninstall:
            return uninstallNodes(preview, appPaths: appPaths)
        case .optimize:
            return []
        }
    }

    /// One section per app with everything that goes with it, then what Mole keeps and what
    /// it only lists.
    private static func uninstallNodes(_ preview: MolePreview, appPaths: [String: String]) -> [ReviewNode] {
        typealias Section = MolePreview.UninstallSection
        func row(_ entry: MolePathEntry, kind: ReviewNode.Kind) -> ReviewNode {
            ReviewNode(
                id: entry.id, kind: kind, title: (entry.path as NSString).lastPathComponent,
                subtitle: PathText.pretty((entry.path as NSString).deletingLastPathComponent),
                size: entry.size, path: entry.path, isProtected: false, children: nil,
                section: entry.section)
        }
        var appOrder: [String] = []
        for entry in preview.paths where MolePreview.isUninstallRemoval(entry) {
            let name = entry.group ?? "Other"
            if !appOrder.contains(name) { appOrder.append(name) }
        }
        var nodes = appOrder.map { name in
            let rows = preview.paths.filter {
                ($0.group ?? "Other") == name
                    && (MolePreview.isUninstallRemoval($0) || $0.section == Section.reviewOnly)
            }
            let removed = rows.filter(MolePreview.isUninstallRemoval)
            let bytes = removed.reduce(UInt64(0)) { $0 &+ ($1.size ?? 0) }
            let leftovers = removed.count - 1
            let leftInPlace = rows.count - removed.count
            var subtitle = leftovers > 0
                ? "App and \(leftovers) related \(leftovers == 1 ? "item" : "items")"
                : "App only"
            if leftInPlace > 0 { subtitle += " · \(leftInPlace) left in place" }
            return ReviewNode(
                id: "app|" + name, kind: .section, title: name,
                subtitle: subtitle,
                size: bytes, path: nil, isProtected: false,
                children: rows.map { row($0, kind: $0.section == Section.reviewOnly ? .info : .path) },
                appPath: appPaths[name])
        }
        let kept = preview.paths.filter { $0.section == Section.kept }
        if !kept.isEmpty {
            nodes.append(
                ReviewNode(
                    id: "section|kept", kind: .section, title: Section.kept,
                    subtitle: "Settings and documents stay, in case you reinstall", size: nil,
                    path: nil, isProtected: false,
                    children: kept.map { row($0, kind: .info) }))
        }
        return nodes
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

/// Optimize's preview as a checklist: what Mole would change, what needs attention, and
/// which steps need an administrator password.
private struct OptimizeChecklist<Header: View>: View {
    let categories: [MoleCategory]
    let adminTasks: Set<String>
    @ViewBuilder var header: Header

    var body: some View {
        List {
            header
                .listRowInsets(EdgeInsets(top: 4, leading: 0, bottom: 12, trailing: 0))
                .listRowSeparator(.hidden)
            ForEach(categories) { category in
                Section {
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
                } header: {
                    HStack {
                        Text(category.name)
                        if adminTasks.contains(category.name) {
                            Spacer()
                            Label("Needs password", systemImage: "lock.shield")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .help("macOS asks for an administrator password for this step.")
                        }
                    }
                }
            }
        }
        .listStyle(.inset)
        .scrollContentBackground(.hidden)
        .scrollEdgeEffectStyle(.hard, for: .vertical)
    }
}

/// Installers as a checklist: tick what goes to the Trash, see where each one is.
private struct InstallerChecklist<Header: View>: View {
    @Bindable var cleanUp: CleanUpModel
    let entries: [MolePathEntry]
    @ViewBuilder var header: Header

    private var allSelected: Bool {
        !entries.isEmpty && entries.allSatisfy { cleanUp.installerSelection.contains($0.path) }
    }

    var body: some View {
        List {
            header
                .listRowInsets(EdgeInsets(top: 4, leading: 0, bottom: 12, trailing: 0))
                .listRowSeparator(.hidden)
            Section {
                ForEach(entries) { entry in
                    row(entry)
                }
            } header: {
                HStack {
                    Text("Installers")
                    Spacer()
                    Button(allSelected ? "Deselect All" : "Select All") {
                        cleanUp.installerSelection = allSelected ? [] : Set(entries.map(\.path))
                    }
                    .buttonStyle(.link)
                    .font(.callout)
                }
            } footer: {
                Label(
                    "Disk images and packages start selected. Zip archives don't, since one may be the only copy of something you kept.",
                    systemImage: "info.circle")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .padding(.top, 6)
            }
        }
        .listStyle(.inset)
        .scrollContentBackground(.hidden)
        .scrollEdgeEffectStyle(.hard, for: .vertical)
    }

    private func binding(for path: String) -> Binding<Bool> {
        Binding(
            get: { cleanUp.installerSelection.contains(path) },
            set: { isOn in
                if isOn { cleanUp.installerSelection.insert(path) } else { cleanUp.installerSelection.remove(path) }
            })
    }

    private func row(_ entry: MolePathEntry) -> some View {
        let name = (entry.path as NSString).lastPathComponent
        let folder = PathText.pretty((entry.path as NSString).deletingLastPathComponent)
        return HStack(spacing: 10) {
            Toggle(isOn: binding(for: entry.path)) {
                HStack(spacing: 10) {
                    Image(nsImage: AppIconCache.icon(for: entry.path))
                        .resizable()
                        .frame(width: 24, height: 24)
                        .accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 1) {
                        Text(name)
                            .lineLimit(1)
                            .truncationMode(.middle)
                        Text(folder)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                }
            }
            .toggleStyle(.checkbox)
            .accessibilityLabel("\(name), in \(folder), \(entry.size.map(\.formattedBytes) ?? "size unknown")")
            Spacer(minLength: 8)
            Text(entry.size.map(\.formattedBytes) ?? "—")
                .monospacedDigit()
                .frame(minWidth: 72, alignment: .trailing)
            Button {
                NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: entry.path)])
            } label: {
                Image(systemName: "magnifyingglass")
            }
            .buttonStyle(.borderless)
            .help("Show in Finder")
            .accessibilityLabel("Show \(name) in Finder")
        }
        .padding(.vertical, 2)
        .help(PathText.pretty(entry.path))
        .contextMenu {
            Button("Show in Finder") {
                NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: entry.path)])
            }
            Button("Copy Path") {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(entry.path, forType: .string)
            }
        }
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

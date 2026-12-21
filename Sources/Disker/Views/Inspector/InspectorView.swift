import DiskerCore
import SwiftUI

struct InspectorView: View {
    @Bindable var model: AppModel

    /// What the panel describes: the pinned selection first, then whatever is under the
    /// pointer, then the folder the chart is centred on.
    private var focusSegment: SunburstSegment? {
        model.selectedSegment ?? model.hoveredSegment ?? model.currentRootSegment
    }

    private var focus: FileNode? { focusSegment?.node }

    private static let relativeFormatter: RelativeDateTimeFormatter = {
        let formatter = RelativeDateTimeFormatter()
        formatter.unitsStyle = .full
        return formatter
    }()

    var body: some View {
        Group {
            switch model.scanState {
            case .scanning(let progress):
                scanning(progress)
            case .loaded:
                details
            case .idle, .failed:
                ContentUnavailableView("No Scan", systemImage: "chart.pie")
            }
        }
        // Every state has to stretch. The hosting controller turns the view's maximum size
        // into a constraint, and a placeholder with a fixed height capped the whole split
        // view, leaving it a band across the middle of the window before the first scan.
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        // No width, no material. This is hosted by an `NSSplitViewItem` inspector, which
        // supplies the column sizing and renders the panel itself.
    }

    /// While scanning there is nothing to inspect yet. A placeholder says so, rather than an
    /// empty column with a stray divider.
    private func scanning(_ progress: ScanProgress?) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Scanning")
                .font(.headline)
            ProgressView()
                .progressViewStyle(.linear)
            if let progress {
                FactRow("Files so far", progress.filesScanned.formatted())
                    .monospacedDigit()
            }
            Text("Details appear here when the scan finishes.")
                .font(.callout)
                .foregroundStyle(.secondary)
            Spacer()
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var details: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                header
                if let focus, !focus.children.isEmpty {
                    largestItems(of: focus)
                }
                about
                actions
                Divider().opacity(0.5)
                scanNotes
            }
            .padding(16)
        }
    }

    // MARK: - Header

    @ViewBuilder
    private var header: some View {
        if let focus {
            VStack(alignment: .leading, spacing: 8) {
                selectionState
                HStack(spacing: 12) {
                    Image(systemName: focus.isDirectory ? "folder.fill" : "doc.fill")
                        .font(.system(size: 30))
                        .foregroundStyle(
                            (model.selectedSegment ?? model.hoveredSegment)?.category.color ?? .accentColor
                        )
                        .accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(model.displayName(of: focus) ?? focus.name)
                            .font(.title3.weight(.semibold))
                            .lineLimit(2)
                        HStack(spacing: 6) {
                            Text(focus.size.formattedBytes)
                            if let share = shareOfParent(focus) {
                                Text(share).foregroundStyle(.secondary)
                            }
                        }
                        .font(.callout)
                        .monospacedDigit()
                    }
                    Spacer()
                }
            }
        }
    }

    /// Says whether the panel is showing a pinned selection or just following the pointer.
    /// Without this a hover and a click looked identical, and a selection could not be let go
    /// of without clicking empty chart.
    @ViewBuilder
    private var selectionState: some View {
        if model.selectedSegment != nil {
            HStack(spacing: 6) {
                Label("Selected", systemImage: "pin.fill")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.tint)
                Spacer()
                // Clears the hover too: with the window inactive no mouse-exit arrives, and the
                // panel went on describing whatever the pointer last crossed.
                Button("Clear") {
                    model.selectedSegment = nil
                    model.hoveredSegment = nil
                }
                    .buttonStyle(.link)
                    .font(.caption)
                    .keyboardShortcut(.escape, modifiers: [])
                    .help("Clear the selection (Esc)")
            }
        } else if model.hoveredSegment != nil {
            Text("Under the pointer · click to select")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    private func shareOfParent(_ node: FileNode) -> String? {
        guard let root = model.currentRoot, root.size > 0, node !== root else { return nil }
        return String(format: "%.1f%%", Double(node.size) / Double(root.size) * 100)
    }

    // MARK: - Largest items

    /// The keyboard and list path into the chart: each row selects that item, a double click
    /// opens it, and the context menu has the same actions as the chart.
    private func largestItems(of node: FileNode) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("Largest Items")
                .font(.subheadline.weight(.medium))
                .foregroundStyle(.secondary)
                .padding(.bottom, 4)

            ForEach(Array(node.children.prefix(8).enumerated()), id: \.offset) { index, child in
                let segment = segment(forChild: child, index: index)
                LargestItemRow(
                    child: child,
                    isSelected: model.selectedSegment?.node === child,
                    select: { model.selectFromClick(segment) },
                    open: { if let segment { model.drillDown(into: segment) } },
                    reveal: { if let segment { model.revealInFinder(segment) } },
                    copyPath: { if let segment { model.copyPath(segment) } },
                    trash: { if let segment { model.requestDeletion(of: segment) } },
                    canTrash: model.canPerformDestructiveActions)
            }
        }
    }

    /// A segment for a child of whatever the panel is describing.
    ///
    /// Uses the chart's own segment when the child is drawn, so selecting from the list lights
    /// the same wedge. Below the chart's last ring it builds one with a negative id, which the
    /// chart never highlights, but which carries the path for Reveal, Copy and Move to Trash.
    private func segment(forChild child: FileNode, index: Int) -> SunburstSegment? {
        if let drawn = model.segments.first(where: { $0.node === child }) { return drawn }
        guard let parent = focusSegment else { return nil }
        let components = parent.components + [child.name]
        return SunburstSegment(
            id: -1000 - index, node: child, ring: -1, startAngle: 0, endAngle: 0,
            category: StorageCategory.classify(components: components), components: components)
    }

    // MARK: - About

    /// Facts about the selected item. Scan-wide figures live in their own section below.
    @ViewBuilder
    private var about: some View {
        if let segment = model.selectedSegment ?? model.hoveredSegment {
            let node = segment.node
            VStack(alignment: .leading, spacing: 7) {
                Text("About")
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(.secondary)

                FactRow("Kind", kindDescription(node))
                FactRow("Category", segment.category.rawValue)

                if node.isDirectory {
                    FactRow("Contains", "\(node.fileCount.formatted()) files")
                    if !node.children.isEmpty {
                        FactRow("Direct items", node.children.count.formatted())
                    }
                }

                if let accessed = node.accessTime {
                    FactRow("Last opened", Self.relativeFormatter.localizedString(for: accessed, relativeTo: Date()))
                } else if node.kind == .file {
                    // Distinguishes "never opened" from "the filesystem doesn't record it",
                    // which matters because the recommendations refuse to guess either way.
                    FactRow("Last opened", "Not recorded")
                }

                if node.flags.contains(.deduplicated) {
                    Label(
                        "Shares storage with another file — counted once, so removing this "
                            + "alone frees nothing.",
                        systemImage: "link"
                    )
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                }
                if node.flags.contains(.inaccessible) {
                    Label("Could not be read during the scan.", systemImage: "lock.fill")
                        .font(.caption)
                        .foregroundStyle(.orange)
                }
                if node.kind == .aggregate {
                    Label(
                        "Stands for many small files grouped together. Open the folder in "
                            + "Finder to act on them individually.",
                        systemImage: "square.stack.3d.up"
                    )
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                }

                Text("Location")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.secondary)
                    .padding(.top, 2)
                Text(PathText.pretty(model.absolutePath(for: segment)))
                    .font(.system(.caption, design: .monospaced))
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
                    .lineLimit(4)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .font(.callout)
            .monospacedDigit()
        }
    }

    private func kindDescription(_ node: FileNode) -> String {
        switch node.kind {
        case .directory: return "Folder"
        case .symlink: return "Symbolic link"
        case .aggregate: return "Grouped items"
        case .file:
            let ext = (node.name as NSString).pathExtension
            return ext.isEmpty ? "File" : "\(ext.uppercased()) file"
        }
    }

    // MARK: - Actions

    @ViewBuilder
    private var actions: some View {
        if let segment = model.selectedSegment ?? model.hoveredSegment {
            VStack(spacing: 8) {
                Button {
                    model.revealInFinder(segment)
                } label: {
                    Label("Show in Finder", systemImage: "folder")
                        .frame(maxWidth: .infinity)
                }
                .controlSize(.large)
                // Bordered rather than glass: these sit inside the inspector's own glass,
                // and the material is never stacked on itself.
                .buttonStyle(.bordered)

                // Never offered for the scanned volume itself: there is no Trash to move a
                // whole disk into.
                if !segment.components.isEmpty {
                    Button(role: .destructive) {
                        model.requestDeletion(of: segment)
                    } label: {
                        Label("Move to Trash…", systemImage: "trash")
                            .frame(maxWidth: .infinity)
                    }
                    .controlSize(.large)
                    .buttonStyle(.bordered)
                    .disabled(segment.node.kind == .aggregate || !model.canPerformDestructiveActions)
                    .help("Asks for confirmation first. Undo with ⌘Z.")
                }
            }
        }
    }

    // MARK: - Scan notes

    /// Scan-wide facts. Each one changes how the headline total should be read.
    @ViewBuilder
    private var scanNotes: some View {
        if case .loaded(let result) = model.scanState {
            VStack(alignment: .leading, spacing: 6) {
                Text("This Scan")
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(.secondary)

                FactRow("Files", result.root.fileCount.formatted())
                FactRow("Time", String(format: "%.1f s", result.duration))
                if result.deduplicatedBytes > 0 {
                    FactRow("Shared, counted once", result.deduplicatedBytes.formattedBytes)
                        .help("Hard links and APFS clones share storage. Disker counts it once.")
                }
                if result.inaccessibleCount > 0 {
                    FactRow("Unreadable folders", result.inaccessibleCount.formatted())
                    Text(unreadableNotice(count: result.inaccessibleCount))
                        .font(.caption)
                        .foregroundStyle(model.hasFullDiskAccess ? Color.secondary : Color.orange)
                        .fixedSize(horizontal: false, vertical: true)
                    if !model.hasFullDiskAccess {
                        Button("Open Privacy Settings…") { model.openFullDiskAccessSettings() }
                            .buttonStyle(.link)
                            .font(.caption)
                    }
                }
            }
            .font(.callout)
            .monospacedDigit()
        }
    }

    /// Explains the unreadable folders in terms of something the user can act on.
    ///
    /// Only advise granting access when that would actually help. Once the grant is held,
    /// what remains is root-owned system state that no amount of Full Disk Access opens.
    private func unreadableNotice(count: Int) -> String {
        if model.hasFullDiskAccess {
            return "Reserved for macOS and unreadable by any app, so the total is slightly low. This is normal."
        }
        return "The total is a lower bound. Full Disk Access gives a complete picture."
    }
}

/// One row of Largest Items: selectable, opens on double click, and carries the chart's
/// context menu.
private struct LargestItemRow: View {
    let child: FileNode
    let isSelected: Bool
    let select: () -> Void
    let open: () -> Void
    let reveal: () -> Void
    let copyPath: () -> Void
    let trash: () -> Void
    var canTrash = true

    var body: some View {
        Button(action: select) {
            HStack(spacing: 8) {
                Image(systemName: iconName)
                    .foregroundStyle(isSelected ? AnyShapeStyle(.white) : AnyShapeStyle(.tint))
                    .frame(width: 16)
                    .accessibilityHidden(true)
                Text(child.name)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Spacer(minLength: 8)
                Text(child.size.formattedBytes)
                    .foregroundStyle(isSelected ? AnyShapeStyle(.white.opacity(0.85)) : AnyShapeStyle(.secondary))
                    .monospacedDigit()
            }
            .font(.callout)
            .foregroundStyle(isSelected ? AnyShapeStyle(.white) : AnyShapeStyle(.primary))
            .padding(.horizontal, 6)
            .padding(.vertical, 4)
            .background(
                isSelected ? AnyShapeStyle(.tint) : AnyShapeStyle(.clear),
                in: .rect(cornerRadius: 6))
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .simultaneousGesture(TapGesture(count: 2).onEnded(open))
        .contextMenu {
            if child.isDirectory, !child.children.isEmpty {
                Button("Open", action: open)
            }
            Button("Show in Finder", action: reveal)
            Button("Copy Path", action: copyPath)
            Divider()
            Button("Move to Trash…", role: .destructive, action: trash)
                .disabled(child.kind == .aggregate || !canTrash)
        }
        .accessibilityLabel("\(child.name), \(child.size.formattedBytes)")
        .accessibilityAddTraits(isSelected ? [.isSelected, .isButton] : .isButton)
        .accessibilityAction(named: "Open", open)
    }

    private var iconName: String {
        switch child.kind {
        case .directory: return "folder.fill"
        case .aggregate: return "ellipsis.circle.fill"
        case .symlink: return "arrow.turn.up.right"
        case .file: return "doc.fill"
        }
    }
}

/// A label on the left and its value on the right, as Finder's Get Info lays out facts.
/// `LabeledContent` only does this inside a `Form`; in a plain stack it runs the two together.
private struct FactRow: View {
    let label: String
    let value: String

    init(_ label: String, _ value: String) {
        self.label = label
        self.value = value
    }

    var body: some View {
        HStack(alignment: .firstTextBaseline) {
            Text(label)
                .foregroundStyle(.secondary)
            Spacer(minLength: 8)
            Text(value)
                .multilineTextAlignment(.trailing)
        }
        .accessibilityElement(children: .combine)
    }
}

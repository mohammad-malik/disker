import AppKit
import DiskerCore
import SwiftUI

/// Uninstall: every app Mole can remove, searchable and sortable, with its real icon.
///
/// Built from `mole uninstall --list`, which reports the exact name Mole accepts for each app
/// ("Parallels Desktop", or a cask token for Homebrew apps). Those names go to Mole as single
/// arguments, so an app whose name has spaces is never split into several.
struct UninstallAppsView: View {
    @Bindable var cleanUp: CleanUpModel

    // Scene storage, so the search and sort survive a visit to another section, which
    // rebuilds this view.
    @SceneStorage("UninstallSearch") private var search = ""
    @SceneStorage("UninstallSortColumn") private var sortColumn = "name"
    @SceneStorage("UninstallSortAscending") private var sortAscending = true

    private var sortOrder: Binding<[KeyPathComparator<AppRow>]> {
        Binding(
            get: {
                let order: SortOrder = sortAscending ? .forward : .reverse
                switch sortColumn {
                case "source": return [KeyPathComparator(\AppRow.source, order: order)]
                case "size": return [KeyPathComparator(\AppRow.size, order: order)]
                default: return [KeyPathComparator(\AppRow.name, comparator: .localizedStandard, order: order)]
                }
            },
            set: { comparators in
                guard let first = comparators.first else { return }
                sortAscending = first.order == .forward
                switch first.keyPath {
                case \AppRow.source: sortColumn = "source"
                case \AppRow.size: sortColumn = "size"
                default: sortColumn = "name"
                }
            })
    }

    struct AppRow: Identifiable {
        let app: MoleApp
        var id: String { app.path }
        var name: String { app.name }
        var source: String { app.isHomebrew ? "Homebrew" : "App" }
        var size: UInt64 { app.size ?? 0 }
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                CategoryBadge(look: CleanUpSectionStyle.look(for: .uninstall), size: 28)
                VStack(alignment: .leading, spacing: 1) {
                    Text("Uninstall Apps")
                        .font(.headline)
                    Text("Choose apps to remove, then preview what Mole would delete with them.")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                TextField("Search Apps", text: $search, prompt: Text("Search"))
                    .textFieldStyle(.roundedBorder)
                    .controlSize(.large)
                    .frame(width: 220)
                    .accessibilityLabel("Search apps")
            }
            .padding(.horizontal, 24)
            .padding(.top, 8)
            .padding(.bottom, 10)

            if let notice = cleanUp.notice {
                CleanUpNote(notice, symbol: "arrow.counterclockwise", tint: .orange)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 24)
                    .padding(.bottom, 8)
            }

            content
        }
        .safeAreaBar(edge: .bottom) { footer }
        .onAppear { cleanUp.loadApps() }
    }

    @ViewBuilder
    private var content: some View {
        switch cleanUp.apps {
        case .notLoaded, .loading:
            VStack(spacing: 12) {
                ProgressView()
                    .progressViewStyle(.linear)
                    .frame(maxWidth: 240)
                Text("Asking Mole for your apps…").foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        case .failed(let failure):
            ContentUnavailableView {
                Label(failure.title, systemImage: "exclamationmark.triangle")
            } description: {
                Text(failure.message)
            } actions: {
                Button("Try Again") { cleanUp.loadApps(force: true) }
                    .buttonStyle(.glass)
            }
        case .loaded:
            Table(rows, selection: $cleanUp.selectedAppPaths, sortOrder: sortOrder) {
                TableColumn("Name", value: \.name, comparator: .localizedStandard) { row in
                    HStack(spacing: 8) {
                        Image(nsImage: AppIconCache.icon(for: row.app.path))
                            .resizable()
                            .frame(width: 20, height: 20)
                            .accessibilityHidden(true)
                        Text(row.name).lineLimit(1)
                    }
                    .help(row.app.path)
                }
                TableColumn("Source", value: \.source) { row in
                    Text(row.source).foregroundStyle(.secondary)
                }
                .width(min: 70, ideal: 90, max: 110)
                TableColumn("Size", value: \.size) { row in
                    Text(row.app.size.map(\.formattedBytes) ?? "—")
                        .monospacedDigit()
                        .frame(maxWidth: .infinity, alignment: .trailing)
                }
                .width(min: 70, ideal: 90, max: 120)
            }
            .alternatingRowBackgrounds(.disabled)
            // The action bar floats over the table's end; the edge effect keeps rows
            // passing underneath from reading through the glass.
            .scrollEdgeEffectStyle(.hard, for: .vertical)
            .contextMenu(forSelectionType: String.self) { paths in
                Button("Show in Finder") {
                    NSWorkspace.shared.activateFileViewerSelecting(paths.map { URL(fileURLWithPath: $0) })
                }
            }
            // A search with no hits says so, rather than leaving a blank striped table.
            .overlay {
                if rows.isEmpty, !search.isEmpty {
                    ContentUnavailableView.search(text: search)
                }
            }
        }
    }

    private var rows: [AppRow] {
        guard case .loaded(let apps) = cleanUp.apps else { return [] }
        let query = search.trimmingCharacters(in: .whitespaces)
        return apps
            .filter { query.isEmpty || $0.name.localizedCaseInsensitiveContains(query) || $0.uninstallName.localizedCaseInsensitiveContains(query) }
            .map(AppRow.init)
            .sorted(using: sortOrder.wrappedValue)
    }

    private var footer: some View {
        let selected = cleanUp.selectedApps
        let bytes = selected.reduce(UInt64(0)) { $0 &+ ($1.size ?? 0) }
        return GlassActionBar {
            Button("Refresh") { cleanUp.loadApps(force: true) }
                .buttonStyle(.glass)
                .disabled(cleanUp.isBusy)
        } trailing: {
            GlassStatusText(
                text: selected.isEmpty
                    ? "No apps selected"
                    : "\(selected.count) selected · \(bytes.formattedBytes)")
                .monospacedDigit()
            Button("Preview Uninstall") { cleanUp.preview() }
                .buttonStyle(.glassProminent)
                .keyboardShortcut(.defaultAction)
                .disabled(selected.isEmpty || cleanUp.isBusy)
        }
    }
}

/// App icons, looked up once per path. `NSWorkspace.icon(forFile:)` reads the bundle from
/// disk on the main thread, and the table asks for every visible row on each render, which
/// is what held the Uninstall Apps tab for a third of a second when it opened.
@MainActor
enum AppIconCache {
    private static var icons: [String: NSImage] = [:]

    static func icon(for path: String) -> NSImage {
        if let cached = icons[path] { return cached }
        let icon = NSWorkspace.shared.icon(forFile: path)
        icon.size = NSSize(width: 20, height: 20)
        icons[path] = icon
        return icon
    }
}

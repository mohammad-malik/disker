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
            HStack {
                Text("Choose apps to remove, then preview what Mole would delete with them.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                Spacer()
                TextField("Search Apps", text: $search)
                    .textFieldStyle(.roundedBorder)
                    .frame(width: 220)
                    .accessibilityLabel("Search apps")
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 10)

            if let notice = cleanUp.notice {
                Label(notice, systemImage: "arrow.counterclockwise")
                    .font(.callout)
                    .foregroundStyle(.orange)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 20)
                    .padding(.bottom, 8)
            }

            content
            Divider()
            footer
                .padding(.horizontal, 20)
                .padding(.vertical, 12)
        }
        .onAppear { cleanUp.loadApps() }
    }

    @ViewBuilder
    private var content: some View {
        switch cleanUp.apps {
        case .notLoaded, .loading:
            VStack(spacing: 10) {
                ProgressView()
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
            }
        case .loaded:
            Table(rows, selection: $cleanUp.selectedAppPaths, sortOrder: sortOrder) {
                TableColumn("Name", value: \.name, comparator: .localizedStandard) { row in
                    HStack(spacing: 8) {
                        Image(nsImage: NSWorkspace.shared.icon(forFile: row.app.path))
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
        return HStack {
            Text(
                selected.isEmpty
                    ? "No apps selected"
                    : "\(selected.count) selected · \(bytes.formattedBytes)"
            )
            .monospacedDigit()
            .foregroundStyle(.secondary)
            Spacer()
            Button("Refresh") { cleanUp.loadApps(force: true) }
                .disabled(cleanUp.isBusy)
            Button("Preview Uninstall") { cleanUp.preview() }
                .buttonStyle(.borderedProminent)
                .controlSize(.large)
                .keyboardShortcut(.defaultAction)
                .disabled(selected.isEmpty || cleanUp.isBusy)
        }
    }
}

import AppKit
import DiskerCore
import SwiftUI

/// Edits one of Mole's own lists: protected locations, or the folders Purge searches.
///
/// These are the plain-text files Mole reads on every run, so a change here takes effect the
/// next time Mole runs, from Disker or from Terminal alike.
struct MoleListEditor: View {
    enum Kind: String, Identifiable {
        case whitelist
        case purgePaths

        var id: String { rawValue }

        var title: String {
            switch self {
            case .whitelist: return "Protected Locations"
            case .purgePaths: return "Project Folders"
            }
        }

        var explanation: String {
            switch self {
            case .whitelist:
                return "Clean and Project Files never remove anything that matches these. "
                    + "A * at the end matches everything that starts with the path."
            case .purgePaths:
                return "Where Project Files looks for build folders. When this list is empty, "
                    + "Mole searches its usual places, such as ~/Projects, ~/GitHub and ~/Developer."
            }
        }
    }

    @Bindable var cleanUp: CleanUpModel
    let kind: Kind
    @Environment(\.dismiss) private var dismiss

    @State private var selection: Set<String> = []
    @State private var newEntry = ""

    private var entries: [String] {
        kind == .whitelist ? cleanUp.whitelist : cleanUp.purgePaths
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(kind.title)
                .font(.title3.weight(.semibold))
            Text(kind.explanation)
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            if let problem {
                Label(problem, systemImage: "exclamationmark.triangle.fill")
                    .font(.callout)
                    .foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if cleanUp.isRunning {
                Label("Mole is running. Its settings can't change until it finishes.", systemImage: "lock")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }

            List(entries, id: \.self, selection: $selection) { entry in
                HStack(spacing: 6) {
                    Text(entry)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    if let reason = ignoredReason(entry) {
                        Spacer(minLength: 4)
                        Label("Mole ignores this", systemImage: "exclamationmark.triangle")
                            .labelStyle(.iconOnly)
                            .foregroundStyle(.orange)
                            .help("Mole ignores this entry: \(reason).")
                    }
                }
                .help(entry)
            }
            .listStyle(.bordered)
            .alternatingRowBackgrounds()
            .frame(minHeight: 220)
            .onDeleteCommand(perform: removeSelected)
            .disabled(cleanUp.isRunning)

            HStack(spacing: 6) {
                Button {
                    choose()
                } label: {
                    Image(systemName: "plus")
                }
                .help(kind == .whitelist ? "Choose a file or folder to protect" : "Choose a folder")
                .accessibilityLabel("Add")
                Button {
                    removeSelected()
                } label: {
                    Image(systemName: "minus")
                }
                .disabled(selection.isEmpty || cleanUp.isRunning)
                .help("Remove the selected entries")
                .accessibilityLabel("Remove")

                TextField(
                    kind == .whitelist ? "Add a path or pattern, e.g. ~/Library/Caches/MyApp*" : "Add a folder path",
                    text: $newEntry
                )
                .textFieldStyle(.roundedBorder)
                .onSubmit(addTyped)
                Button("Add", action: addTyped)
                    .disabled(typedProblem != nil)
            }
            .controlSize(.regular)
            .disabled(cleanUp.isRunning)

            if let typedProblem, !newEntry.trimmingCharacters(in: .whitespaces).isEmpty {
                Text("Mole won't accept this: \(typedProblem).")
                    .font(.caption)
                    .foregroundStyle(.orange)
            }
            if let error = cleanUp.lastError {
                Text(error)
                    .font(.caption)
                    .foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
            }

            HStack {
                Text(MoleConfigFile(kind: kind == .whitelist ? .whitelist : .purgePaths).url.path)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .textSelection(.enabled)
                Spacer()
                Button("Done") {
                    cleanUp.lastError = nil
                    dismiss()
                }
                .keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
        .frame(width: 560)
        .onAppear { cleanUp.reloadConfigFiles() }
    }

    private var fileKind: MoleConfigFile.Kind { kind == .whitelist ? .whitelist : .purgePaths }

    private var problem: String? {
        kind == .whitelist ? cleanUp.whitelistProblem : cleanUp.purgePathsProblem
    }

    /// The same check Mole makes when it reads the file, so nothing is added that it would
    /// drop with a warning.
    private var typedProblem: String? {
        MoleConfigFile.problem(with: newEntry, kind: fileKind)
    }

    private func ignoredReason(_ entry: String) -> String? {
        guard kind == .whitelist else { return MoleConfigFile.problem(with: entry, kind: .purgePaths) }
        return cleanUp.whitelistMatcher?.rejected.first { $0.entry == entry }?.reason
    }

    private func add(_ entry: String) {
        cleanUp.lastError = nil
        switch kind {
        case .whitelist: cleanUp.protect(entry)
        case .purgePaths: cleanUp.addPurgePath(entry)
        }
    }

    private func addTyped() {
        let entry = newEntry.trimmingCharacters(in: .whitespaces)
        guard !entry.isEmpty, typedProblem == nil else { return }
        add(entry)
        newEntry = ""
    }

    private func removeSelected() {
        guard !cleanUp.isRunning else { return }
        cleanUp.lastError = nil
        for entry in selection {
            switch kind {
            case .whitelist: cleanUp.unprotect(entry)
            case .purgePaths: cleanUp.removePurgePath(entry)
            }
        }
        selection = []
    }

    private func choose() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = kind == .whitelist
        panel.allowsMultipleSelection = true
        panel.directoryURL = URL(fileURLWithPath: NSHomeDirectory())
        panel.prompt = kind == .whitelist ? "Protect" : "Add"
        guard panel.runModal() == .OK else { return }
        let home = NSHomeDirectory()
        for url in panel.urls {
            let path = url.path
            add(path.hasPrefix(home + "/") ? "~" + path.dropFirst(home.count) : path)
        }
    }
}

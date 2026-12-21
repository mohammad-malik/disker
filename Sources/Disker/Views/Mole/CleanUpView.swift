import AppKit
import DiskerCore
import SwiftUI

/// The Clean Up page: Mole's tools as a native workspace.
///
/// Every operation follows the same steps — Preview, Review, Confirm, Run, Done — and never
/// skips one. A failed or stopped preview leads back to the start, never to a run, and the
/// destructive button only exists on the Review step of a successful preview taken in the
/// last fifteen minutes.
///
/// The page itself is content layer and uses standard fills. Only the floating tool switcher
/// and each step's action bar are glass — see `CleanUpChrome`.
struct CleanUpView: View {
    @Bindable var model: AppModel
    @Bindable var cleanUp: CleanUpModel

    @State private var editingList: MoleListEditor.Kind?
    /// Which way the last tool switch travelled, so the new page arrives from that side.
    @State private var travelsForward = true

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        ZStack {
            // One page per tool. Switching tools replaces the page with a directional glide,
            // started by the switcher in the same spring as its highlight, so the two move as
            // one gesture. The header sits outside this identity, so it never moves.
            content
                .id(cleanUp.operation)
                .transition(pageTransition)
        }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            // Steps within one tool (Preview → Review → Done) cross-fade.
            .animation(reduceMotion ? nil : .smooth(duration: 0.3), value: phaseKey)
            // The switcher floats over the content rather than sitting in a strip above it:
            // whatever scrolls runs underneath, behind the scroll edge effect.
            .safeAreaBar(edge: .top) { header }
            .background(.background)
        .onAppear {
            cleanUp.reloadConfigFiles()
            if cleanUp.version == nil { cleanUp.checkInstallation() }
        }
        .onChange(of: cleanUp.operation) { _, operation in
            if operation == .uninstall { cleanUp.loadApps() }
        }
        .sheet(item: $editingList) { kind in
            MoleListEditor(cleanUp: cleanUp, kind: kind)
        }
        .alert(
            confirmationTitle, isPresented: $cleanUp.confirmingRun,
            presenting: cleanUp.runnablePreview
        ) { _ in
            Button(confirmationButton, role: cleanUp.operation == .optimize ? nil : .destructive) { cleanUp.run() }
            Button("Cancel", role: .cancel) {}
        } message: { preview in
            Text(confirmationMessage(preview))
        }
        // Clean in Terminal deletes as permanently as Clean here, so it gets the same
        // destructive confirmation, not a softer one for leaving the app. It is optional:
        // Clean finishes here; Terminal is only the way to include system caches.
        .alert(handoffTitle, isPresented: $cleanUp.confirmingHandoff) {
            Button("Delete Permanently in Terminal", role: .destructive) { cleanUp.handOffToTerminal() }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text(handoffMessage)
        }
        .alert(
            "Couldn't finish",
            isPresented: .init(
                get: { cleanUp.lastError != nil }, set: { if !$0 { cleanUp.lastError = nil } })
        ) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(cleanUp.lastError ?? "")
        }
    }

    /// The new page glides in from the side the highlight travelled to, softly blurred, while
    /// the old one fades out quickly so the two layouts barely overlap.
    private var pageTransition: AnyTransition {
        guard !reduceMotion else { return .identity }
        let distance: CGFloat = travelsForward ? 36 : -36
        return .asymmetric(
            insertion: .modifier(
                active: PageMotion(x: distance, blur: 8, opacity: 0),
                identity: PageMotion(x: 0, blur: 0, opacity: 1)),
            removal: .modifier(
                active: PageMotion(x: -distance * 0.4, blur: 6, opacity: 0),
                identity: PageMotion(x: 0, blur: 0, opacity: 1)
            ).animation(.easeOut(duration: 0.1)))
    }

    /// Which step is on screen, for the cross-fade between steps.
    private var phaseKey: String {
        switch cleanUp.phase {
        case .idle: return "idle"
        case .previewing: return "previewing"
        case .review: return "review"
        case .running: return "running"
        case .done: return "done"
        case .failed: return "failed"
        }
    }

    // MARK: - Header

    /// The tool switcher and Mole's settings, floating on glass above the page.
    ///
    /// The segmented control and the settings button share one container, so the two glass
    /// shapes read as one floating group and sample each other rather than stacking.
    private var header: some View {
        GlassEffectContainer(spacing: 12) {
            HStack(spacing: 12) {
                GlassSegmentedSwitcher(
                    label: "Tool",
                    options: MoleOperation.allCases,
                    selection: $cleanUp.operation,
                    title: \.title,
                    willSelect: { from, to in
                        let all = MoleOperation.allCases
                        travelsForward =
                            (all.firstIndex(of: to) ?? 0) > (all.firstIndex(of: from) ?? 0)
                    }
                )
                // One preview or run at a time, so Stop always means the one on screen.
                .disabled(cleanUp.isBusy)

                Spacer(minLength: 8)

                Menu {
                    Button("Protected Locations…") { editingList = .whitelist }
                    Button("Project Folders…") { editingList = .purgePaths }
                    Divider()
                    Link("About Mole", destination: URL(string: "https://github.com/tw93/mole")!)
                } label: {
                    Label("Mole Settings", systemImage: "slider.horizontal.3")
                }
                .menuIndicator(.hidden)
                .buttonStyle(.glass)
                .fixedSize()
                .disabled(cleanUp.isRunning)
                .help(cleanUp.isRunning
                    ? "Mole's settings can't change while it runs"
                    : "Protected locations and project folders")
            }
        }
        .controlSize(.large)
        .padding(.horizontal, 20)
        .padding(.top, 10)
        .padding(.bottom, 6)
    }

    // MARK: - Content

    @ViewBuilder
    private var content: some View {
        if !cleanUp.isInstalled {
            notInstalled
        } else {
            switch cleanUp.phase {
            case .idle:
                if cleanUp.operation == .uninstall {
                    UninstallAppsView(cleanUp: cleanUp)
                } else {
                    start
                }
            case .previewing(let started):
                CleanUpPreviewing(cleanUp: cleanUp, started: started)
            case .review(let preview):
                CleanUpReview(model: model, cleanUp: cleanUp, preview: preview)
            case .running(let progress):
                CleanUpRunning(cleanUp: cleanUp, progress: progress)
            case .done(let outcome):
                CleanUpDone(model: model, cleanUp: cleanUp, outcome: outcome)
            case .failed(let failure, let log):
                failed(failure, log: log)
            }
        }
    }

    /// The Start step: what this tool does, said plainly, and one button to preview it.
    private var start: some View {
        let operation = cleanUp.operation
        return ScrollView {
            VStack(spacing: 20) {
                VStack(spacing: 14) {
                    CategoryBadge(look: CleanUpSectionStyle.look(for: operation), size: 64)
                    VStack(spacing: 6) {
                        Text(operation.title)
                            .font(.largeTitle.weight(.semibold))
                        Text(operation.summary)
                            .font(.title3)
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)
                            .frame(maxWidth: 440)
                    }

                    if operation == .clean, let headline = cleanUp.headline,
                        let checked = cleanUp.headlineCheckedAt
                    {
                        Text(
                            "Last preview found \(headline.totalReclaimable.formattedBytes) "
                                + "\(checked.formatted(.relative(presentation: .named))). "
                                + "Preview again before cleaning.")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                            .monospacedDigit()
                    }

                    if let notice = cleanUp.notice {
                        CleanUpNote(notice, symbol: "arrow.counterclockwise", tint: .orange)
                            .multilineTextAlignment(.center)
                            .frame(maxWidth: 460)
                    }

                    if operation == .purge {
                        Toggle("Include empty build folders", isOn: $cleanUp.includeEmpty)
                            .toggleStyle(.checkbox)
                    }

                    Button {
                        cleanUp.preview()
                    } label: {
                        Label("Preview", systemImage: "eye")
                            .frame(minWidth: 140)
                    }
                    .buttonStyle(.glassProminent)
                    .controlSize(.extraLarge)
                    // Preview changes nothing, so it may answer Return.
                    .keyboardShortcut(.defaultAction)
                    .disabled(cleanUp.isBusy)
                    .padding(.top, 4)

                    Text("Nothing is changed until you review and confirm.")
                        .font(.caption)
                        .foregroundStyle(.tertiary)
                }
                .padding(.top, 28)

                CleanUpCard {
                    HonestyNote(operation: operation)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }

                if operation == .clean {
                    CleanUpCard {
                        RecentActivity(cleanUp: cleanUp)
                    }
                }

                if let version = cleanUp.version {
                    Text("Powered by Mole \(version)")
                        .font(.caption)
                        .foregroundStyle(.tertiary)
                }
            }
            .cleanUpColumn(maxWidth: 560)
        }
    }

    private func failed(_ failure: MoleFailure, log: String) -> some View {
        ContentUnavailableView {
            Label(failure.title, systemImage: "exclamationmark.triangle")
        } description: {
            Text(failure.message)
                .textSelection(.enabled)
        } actions: {
            Button("Try Again") { cleanUp.preview() }
                .buttonStyle(.glassProminent)
                .disabled(cleanUp.isBusy)
            Button("Back") { cleanUp.reset() }
                .buttonStyle(.glass)
        }
        .controlSize(.large)
    }

    private var notInstalled: some View {
        ContentUnavailableView {
            Label("Mole isn't installed", systemImage: "shippingbox")
        } description: {
            Text(
                "Clean Up uses Mole, a free command-line tool, for caches, project files and "
                    + "app removal. Install it with Homebrew, then check again.")
        } actions: {
            Button("Copy Install Command") {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString("brew install mole", forType: .string)
            }
            .buttonStyle(.glass)
            Button("Check Again") { cleanUp.checkInstallation() }
                .buttonStyle(.glassProminent)
        }
        .controlSize(.large)
    }

    // MARK: - Confirmation wording

    private var confirmationTitle: String {
        guard let preview = cleanUp.runnablePreview else { return "" }
        let bytes = reviewedBytes(preview).formattedBytes
        switch preview.operation {
        case .clean: return "Permanently delete \(bytes) of caches and logs?"
        case .purge: return "Permanently delete \(preview.paths.count) build folders (\(bytes))?"
        case .installer:
            let chosen = preview.paths.filter { cleanUp.installerSelection.contains($0.path) }
            let total = chosen.reduce(UInt64(0)) { $0 &+ ($1.size ?? 0) }.formattedBytes
            return chosen.count == 1
                ? "Move \((chosen[0].path as NSString).lastPathComponent) to the Trash?"
                : "Move \(chosen.count) installers (\(total)) to the Trash?"
        case .uninstall:
            let apps = cleanUp.selectedApps
            return apps.count == 1 ? "Uninstall \(apps[0].name)?" : "Uninstall \(apps.count) apps?"
        case .optimize: return "Optimize your Mac?"
        }
    }

    private var confirmationButton: String {
        switch cleanUp.operation {
        case .clean, .purge: return "Delete Permanently"
        case .installer: return "Move to Trash"
        case .uninstall: return "Uninstall"
        case .optimize: return "Optimize"
        }
    }

    /// The same figure the Review header shows, from the same matcher.
    private func reviewedBytes(_ preview: MolePreview) -> UInt64 {
        let protectedBytes = ReviewNodeBuilder.protectedBytes(in: preview, matcher: cleanUp.whitelistMatcher)
        let total = preview.reclaimableBytes
        return total > protectedBytes ? total - protectedBytes : 0
    }

    private func cleanWarnings(_ preview: MolePreview, inTerminal: Bool) -> [String] {
        var lines: [String] = []
        lines.append("Mole deletes these files permanently. They don't go to the Trash, and this can't be undone.")
        // Said whether or not the Trash has anything in it now: Mole empties it by default,
        // and anything trashed between this preview and the run goes with it.
        if preview.notes.contains(where: { if case .emptiesTrash = $0 { return true } else { return false } }) {
            lines.append("Mole also empties your Trash. Protect the Trash in the list if you want to keep it.")
        } else if !cleanUp.isProtected(NSHomeDirectory() + "/.Trash") {
            lines.append("Mole also empties the Trash by default. Protect it from Mole Settings to keep what's in it.")
        }
        if inTerminal {
            lines.append("In Terminal, Mole can also clean system caches this preview didn't include. It asks for your administrator password first unless an administrator session is already active.")
        } else if preview.notes.contains(.adminStepsSkipped) {
            // clean.sh adopts an administrator session that is already active, even without a
            // terminal, so "always skipped" would not be true.
            lines.append("This preview left out system caches, which need an administrator password. Mole includes them only if an administrator session is already active.")
        }
        return lines
    }

    private func confirmationMessage(_ preview: MolePreview) -> String {
        var lines: [String] = []
        switch preview.operation {
        case .clean:
            lines += cleanWarnings(preview, inTerminal: false)
            lines.append("Protected locations are always skipped.")
        case .purge:
            lines.append("Mole deletes these folders permanently. Your projects' tools can rebuild them, but they don't go to the Trash.")
            lines.append("Mole skips projects you worked on recently.")
            lines.append("Protected locations are always skipped.")
        case .installer:
            lines.append("You can put them back from the Trash until you empty it.")
        case .uninstall:
            let removals = preview.paths.filter(MolePreview.isUninstallRemoval)
            let bytes = removals.reduce(UInt64(0)) { $0 &+ ($1.size ?? 0) }.formattedBytes
            lines.append("Disker moves the \(cleanUp.selectedApps.count == 1 ? "app" : "apps") and \(max(removals.count - cleanUp.selectedApps.count, 0)) related items (\(bytes)) to the Trash. Personal data Mole keeps stays where it is.")
            if removals.contains(where: { $0.section == MolePreview.UninstallSection.system }) {
                lines.append("Some files belong to the system, so macOS asks for an administrator password to move them.")
            }
            if cleanUp.selectedApps.contains(where: \.isHomebrew) {
                lines.append("Homebrew is also told the app is gone, so it doesn't install it again.")
            }
        case .optimize:
            lines.append("Mole refreshes caches and services and repairs what its checks found. Nothing is deleted that you'd want back.")
            let steps = OptimizeAdminSteps.steps(in: preview.categories)
            if !steps.isEmpty {
                lines.append("To \(steps.map(\.phrase).formatted(.list(type: .and))), macOS asks for an administrator password first. If you cancel it, the rest still runs.")
            }
        }
        return lines.joined(separator: "\n\n")
    }

    private var handoffTitle: String {
        guard let preview = cleanUp.handoffPreview else { return "Clean in Terminal?" }
        return "Permanently delete \(reviewedBytes(preview).formattedBytes) of caches and logs in Terminal?"
    }

    private var handoffMessage: String {
        let command = cleanUp.terminalCommand()
        guard let preview = cleanUp.handoffPreview else { return command }
        let lines = cleanWarnings(preview, inTerminal: true) + ["Protected locations are always skipped.", command]
        return lines.joined(separator: "\n\n")
    }
}

/// What the operation will actually do with files, said before anything runs.
struct HonestyNote: View {
    let operation: MoleOperation

    var body: some View {
        switch operation {
        case .clean:
            Label(
                "Clean deletes files permanently and empties the Trash, unless you protect it. "
                    + "System caches are left out unless an administrator session is already active.",
                systemImage: "exclamationmark.triangle")
        case .purge:
            Label(
                "Build folders are deleted permanently. Your project tools can rebuild them. "
                    + "Mole skips projects you worked on recently.",
                systemImage: "exclamationmark.triangle")
        case .uninstall:
            Label(
                "Apps and their files move to the Trash, so you can put them back. "
                    + "Personal data stays unless you remove it yourself.",
                systemImage: "info.circle")
        case .installer:
            Label(
                "You choose which installers go. They move to the Trash, so you can put them back.",
                systemImage: "info.circle")
        case .optimize:
            Label(
                "A few steps need an administrator password. macOS asks for it; "
                    + "if you cancel, the rest still runs.",
                systemImage: "info.circle")
        }
    }
}

/// Mole's past runs, loaded only when opened: listing them runs Mole, and nothing on this
/// page runs Mole without being asked.
private struct RecentActivity: View {
    @Bindable var cleanUp: CleanUpModel
    @State private var isExpanded = false

    var body: some View {
        DisclosureGroup("Recent Activity", isExpanded: $isExpanded) {
            if cleanUp.history.isEmpty {
                Text("No cleanups recorded yet.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.vertical, 4)
            } else {
                VStack(spacing: 6) {
                    ForEach(cleanUp.history) { session in
                        HStack {
                            Text(session.command.capitalized)
                            Text(session.startDate?.formatted(date: .abbreviated, time: .shortened) ?? session.startedAt)
                                .foregroundStyle(.secondary)
                            Spacer()
                            Text("\(session.items) items")
                                .foregroundStyle(.secondary)
                            Text(session.size.formattedBytes)
                                .frame(minWidth: 70, alignment: .trailing)
                        }
                        .font(.callout)
                        .monospacedDigit()
                    }
                }
                .padding(.top, 4)
            }
        }
        .onChange(of: isExpanded) { _, expanded in
            if expanded { Task { await cleanUp.loadHistory() } }
        }
    }
}

/// Mole's own output, for anyone who wants it. Behind a disclosure so it never stands in for
/// the native view, selectable so it can be copied into a bug report.
struct MoleLogDisclosure: View {
    let log: String
    @State private var isExpanded = false

    var body: some View {
        DisclosureGroup("Show Details", isExpanded: $isExpanded) {
            ScrollView {
                Text(log.isEmpty ? "Mole hasn't printed anything yet." : log)
                    .font(.system(.caption, design: .monospaced))
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(8)
            }
            .frame(height: 200)
            .background(.quaternary.opacity(0.5), in: .rect(cornerRadius: 8))
        }
    }
}

/// Paths the way Finder people read them: `~` for the home folder, and no
/// `/System/Volumes/Data` in front of it.
enum PathText {
    static func pretty(_ path: String) -> String {
        var value = path
        let dataPrefix = "/System/Volumes/Data"
        if value.hasPrefix(dataPrefix + "/") { value = String(value.dropFirst(dataPrefix.count)) }
        let home = NSHomeDirectory()
        if value == home { return "~" }
        if value.hasPrefix(home + "/") { return "~" + value.dropFirst(home.count) }
        return value
    }
}

/// The pieces of a page glide: a short horizontal offset, a blur and a fade.
private struct PageMotion: ViewModifier {
    let x: CGFloat
    let blur: CGFloat
    let opacity: Double

    func body(content: Content) -> some View {
        content
            .offset(x: x)
            .blur(radius: blur)
            .opacity(opacity)
    }
}

import AppKit
import DiskerCore
import RemoveMacAIKit
import SwiftUI

enum DebloatWindow {
    static let id = "debloat"

    /// "RemoveMacAI 1.2.0-beta.1 · 19 Oct 2026", from what the sync script recorded.
    static var provenance: String {
        let parser = DateFormatter()
        parser.locale = Locale(identifier: "en_US_POSIX")
        parser.dateFormat = "yyyy-MM-dd"
        let date = parser.date(from: Debloat.upstreamDate)
            .map { $0.formatted(date: .abbreviated, time: .omitted) } ?? Debloat.upstreamDate
        return "RemoveMacAI \(Debloat.upstreamVersion) · \(date)"
    }
}

/// Asks before quitting while Mole is deleting, and keeps Disker alive until Mole has
/// stopped. Quitting straight away sent only Mole's first interrupt, and the escalation
/// scheduled after it died with the app.
final class DiskerAppDelegate: NSObject, NSApplicationDelegate {
    weak var cleanUp: CleanUpModel?

    @MainActor
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard let cleanUp, cleanUp.isRunning else { return .terminateNow }
        let alert = NSAlert()
        alert.messageText = "Mole is still cleaning up"
        alert.informativeText =
            "Quitting stops Mole. Files it has already deleted stay deleted."
        alert.addButton(withTitle: "Stop and Quit")
        alert.addButton(withTitle: "Cancel")
        alert.buttons.first?.hasDestructiveAction = true
        guard alert.runModal() == .alertFirstButtonReturn else { return .terminateCancel }
        cleanUp.stopRun()
        Task { @MainActor in
            // Waits for a move in hand to finish, however long, and for Mole or Homebrew,
            // which are killed after six seconds. Only an administrator step may be left
            // behind, after fifteen: it runs outside Disker, finishes on its own, and none
            // follows it.
            let deadline = ContinuousClock.now + .seconds(15)
            while cleanUp.isRunning, !cleanUp.isWaitingForAdmin || ContinuousClock.now < deadline {
                try? await Task.sleep(for: .milliseconds(200))
            }
            sender.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }
}

@main
struct DiskerApp: App {
    @NSApplicationDelegateAdaptor(DiskerAppDelegate.self) private var appDelegate
    @State private var model = AppModel()
    @State private var appearance = AppearanceController()

    var body: some Scene {
        WindowGroup {
            ContentView(model: model, appearance: appearance)
                .frame(minWidth: 940, minHeight: 620)
                .task {
                    appDelegate.cleanUp = model.cleanUp
                    appearance.start()
                }
        }
        .defaultSize(width: 1360, height: 880)
        // No `.hiddenTitleBar`: a standard window is what gets the floating glass toolbar,
        // the inset glass sidebar, and Tahoe's larger concentric corners. Hiding the titlebar
        // suppressed all three, which is why none of the real material was visible.
        .windowToolbarStyle(.unified)
        .commands { DiskerCommands(model: model, appearance: appearance) }

        // RemoveMacAI's app, unchanged, in a window of its own. It lays out its own sidebar
        // and sheets, and a resync can redraw any of them, so it is not folded into the
        // split shell where Disker's layout would have to keep pace with upstream's.
        Window("Debloat macOS", id: DebloatWindow.id) {
            DebloatView()
                .frame(minWidth: 860, minHeight: 600)
                // Deleting the models is the point of the window, so the sidebar badge would
                // otherwise go on advertising space that has already been freed.
                .onDisappear { Task { await model.loadAppleIntelligenceBytes() } }
                // Which copy of RemoveMacAI this is, and how old. When a switch stops taking
                // effect after a macOS update, this is what tells the user it is the copy
                // that is behind, and the button is how they catch up.
                .navigationSubtitle(DebloatWindow.provenance)
                .toolbar {
                    if let update = model.availableUpdate {
                        ToolbarItem(placement: .primaryAction) {
                            Link(destination: update.url) {
                                Label("Update Disker to \(update.version)", systemImage: "arrow.down.circle")
                            }
                            .help("Disker \(update.version) carries newer Debloat fixes")
                        }
                    }
                }
        }
        .defaultSize(width: 1000, height: 700)

        Settings { SettingsView(model: model, appearance: appearance) }
            .windowResizability(.contentSize)
    }
}

struct ContentView: View {
    @Bindable var model: AppModel
    @Bindable var appearance: AppearanceController
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        // AppKit, not `NavigationSplitView` — see `SplitShell` for the four SwiftUI
        // routes to behind-window translucency that all ended up under an opaque pane.
        // Reading the two properties here — rather than inside the representable — is what
        // registers them as dependencies of this body, so the column actually moves when the
        // toolbar button or the ⌃⌘I menu item flips the preference.
        SplitShell(
            model: model,
            inspectorVisible: model.showsInspector && model.sectionSupportsInspector,
            sectionSupportsInspector: model.sectionSupportsInspector)
        // The split view has to reach the top of the window for the macOS 27 sidebar to look
        // like a macOS 27 sidebar. SwiftUI lays a representable out inside the window's safe
        // area, which starts below the titlebar, so the columns began 52pt down and the
        // sidebar read as a slab with a strip of window above it — where Finder, Settings and
        // the App Store all run the sidebar to the top edge with the traffic lights on it.
        // AppKit still insets the *contents* of each column, so nothing ends up under the
        // toolbar. Empty on macOS 26, where the columns are inset panels by design.
        .ignoresSafeArea(.container, edges: SystemLook.isFlushSidebar ? .top : [])
        // Presented from the window's root rather than from one column, since it is about the
        // whole app and now appears before anything else, during onboarding.
        .sheet(isPresented: $model.showingAccessSheet) {
            FullDiskAccessSheet(model: model)
        }
        // The title names where you are, the subtitle what you are looking at — the way
        // Finder and Mail title their windows after the selected sidebar item.
        .navigationTitle(model.section.title)
        // Isolated so live scan progress ticks never re-evaluate ContentView.body (S8).
        .modifier(ScanWindowSubtitleModifier(model: model))
        .toolbar { toolbarContent }
        .onAppear { model.markFirstFrameIfNeeded() }
        .task {
            // Its own task: the scan below can take a while, and the model figure is what
            // makes the Debloat row worth noticing in the meantime.
            Task { await model.loadAppleIntelligenceBytes() }
            Task { await model.checkForUpdates() }
            // Single mount discovery + volume info refresh (S11).
            model.refreshVolumes()
            // The last Clean Up figure, read from disk. Mole itself is never run at launch.
            model.cleanUp.loadCachedHeadline()
            // Full Disk Access is settled before the first walk, so the scan does not stall
            // behind a privacy prompt per protected folder.
            await model.prepareForFirstScan()
            // Fresh progressive scan on every launch; no full-tree cache (S1).
            await model.scan()
        }
        // Where people land after granting access in System Settings.
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            model.refreshFullDiskAccess()
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.willTerminateNotification)) { _ in
            model.cleanUp.terminateForQuit()
        }
        // Announced once when a scan finishes, not on every progress tick.
        .onChange(of: isScanning) { wasScanning, scanning in
            guard wasScanning, !scanning, case .loaded(let result) = model.scanState else { return }
            AccessibilityNotification.Announcement(
                "Scan finished. \(result.root.size.formattedBytes) analyzed.").post()
        }
        .confirmationDialog(
            "Move to Trash?",
            isPresented: .init(
                get: { model.pendingDeletion != nil },
                set: { if !$0 { model.pendingDeletion = nil } })
        ) {
            Button("Move to Trash", role: .destructive) { model.confirmDeletion() }
            Button("Cancel", role: .cancel) { model.pendingDeletion = nil }
        } message: {
            if let pending = model.pendingDeletion {
                Text(
                    "\(pending.name) — \(pending.size.formattedBytes)\n\(pending.path)\n\n"
                        + "It goes to the Trash, so you can put it back with ⌘Z or from Finder.")
            }
        }
        // Reversible, unlike the empty below, so the wording leans on that: the reason to stop
        // and ask is the number of folders going at once, not the risk of losing them.
        .confirmationDialog(
            "Move these to the Trash?",
            isPresented: .init(
                get: { model.pendingClusterTrash != nil },
                set: { if !$0 { model.pendingClusterTrash = nil } })
        ) {
            Button("Move to Trash", role: .destructive) { model.confirmClusterTrash() }
            Button("Cancel", role: .cancel) { model.pendingClusterTrash = nil }
        } message: {
            if let pending = model.pendingClusterTrash {
                Text(
                    "\(pending.items.count) × \(pending.family.plural), "
                        + "\(pending.totalSize.formattedBytes) in total.\n\n"
                        + "\(pending.detail)\n\nThey go to the Trash, so ⌘Z puts them all back.")
            }
        }
        // Separate from the dialog above because the promise is the opposite one. Everything
        // else in Disker goes to the Trash and comes back with ⌘Z; this is the one action
        // that cannot, so it says so instead of borrowing the reassuring wording.
        .confirmationDialog(
            "Empty the Trash?",
            isPresented: .init(
                get: { model.pendingTrashEmpty != nil },
                set: { if !$0 { model.pendingTrashEmpty = nil } })
        ) {
            Button("Empty the Trash", role: .destructive) { model.confirmEmptyTrash() }
            Button("Cancel", role: .cancel) { model.pendingTrashEmpty = nil }
        } message: {
            if let pending = model.pendingTrashEmpty {
                Text(
                    "\(pending.size.formattedBytes) in \(pending.path)\n\n"
                        + "These items are deleted permanently. This cannot be undone.")
            }
        }
    }

    @ToolbarContentBuilder
    private var toolbarContent: some ToolbarContent {
        ToolbarItem(placement: .navigation) {
            // `NavigationSplitView` supplied this for free; an AppKit split view does not.
            Button {
                NSSplitViewController.toggleSidebarFromToolbar()
            } label: {
                Label("Toggle Sidebar", systemImage: "sidebar.leading")
            }
            // The shortcut lives on the View menu item, not here — declaring it twice makes
            // neither reliable.
            .help("Show or hide the sidebar (⌃⌘S)")
            .accessibilityLabel("Show or hide the sidebar")
        }

        ToolbarItem(placement: .navigation) {
            // The disk picker from the design mock. Always present, even with one disk:
            // it names what you are looking at, which the window title alone stops doing
            // as soon as an external drive is plugged in.
            Menu {
                ForEach(model.availableVolumes) { volume in
                    Button {
                        Task { await model.select(volume) }
                    } label: {
                        Label(
                            "\(volume.name) — \(volume.totalCapacity.formattedBytes)",
                            systemImage: volume.symbolName)
                    }
                }
                if model.availableVolumes.isEmpty {
                    Text("No volumes found").foregroundStyle(.secondary)
                }
                Divider()
                Button("Refresh Disks") { model.refreshVolumes() }
            } label: {
                Label(
                    model.volumeDisplayName,
                    systemImage: model.selectedVolume?.symbolName ?? "internaldrive")
            }
            .menuIndicator(.visible)
            .help("Analyzing \(model.volumeDisplayName). Choose another disk.")
            .accessibilityLabel("Choose which disk to analyze, currently \(model.volumeDisplayName)")
            .disabled(isScanning)
        }

        ToolbarItem(placement: .primaryAction) {
            // Re-scan and Stop share a place, the way Safari's reload becomes stop while a
            // page loads: one is only ever meaningful when the other is not.
            if isScanning {
                Button {
                    model.cancelScan()
                } label: {
                    Label("Stop", systemImage: "xmark")
                }
                .help("Stop scanning (⌘.)")
                .accessibilityLabel("Stop scanning")
            } else {
                Button {
                    Task { await model.scan() }
                } label: {
                    Label("Re-scan", systemImage: "arrow.clockwise")
                }
                .help("Scan this disk again (⌘R)")
                .accessibilityLabel("Re-scan this disk")
                .disabled(model.cleanUp.isRunning)
            }
        }

        // Separates the inspector toggle into its own glass capsule. It acts on the window's
        // chrome rather than on the data, so grouping it with Re-scan would read as one
        // control. Dropping the whole item — rather than filling it with an EmptyView —
        // is what keeps an empty capsule from being left behind in the sections that have
        // no inspector.
        if model.sectionSupportsInspector {
            ToolbarSpacer(.fixed, placement: .primaryAction)

            ToolbarItem(placement: .primaryAction) {
                Button {
                    withAnimation(reduceMotion ? nil : .spring(response: 0.3, dampingFraction: 0.9)) {
                        model.showsInspector.toggle()
                    }
                } label: {
                    Label(
                        model.showsInspector ? "Hide Details" : "Show Details",
                        systemImage: "sidebar.right")
                }
                .help("Show or hide the details panel (⌃⌘I)")
                .accessibilityLabel(
                    model.showsInspector ? "Hide details panel" : "Show details panel")
            }
        }
    }

    private var isScanning: Bool {
        model.isScanning
    }
}

/// Observes `model.windowSubtitle` in its own view-modifier scope so scan progress updates
/// update the window subtitle without re-evaluating `ContentView.body` or `SplitShell`.
private struct ScanWindowSubtitleModifier: ViewModifier {
    let model: AppModel

    func body(content: Content) -> some View {
        let status = model.windowSubtitle
        content.navigationSubtitle(
            status.isEmpty ? model.volumeDisplayName : "\(model.volumeDisplayName) · \(status)")
    }
}

struct SettingsView: View {
    @Bindable var model: AppModel
    @Bindable var appearance: AppearanceController
    @AppStorage(AppModel.checksForUpdatesKey) private var checksForUpdates = true

    var body: some View {
        Form {
            Section("Appearance") {
                Picker("Theme", selection: $appearance.mode) {
                    ForEach(AppearanceMode.allCases) { mode in
                        Text(mode.label).tag(mode)
                    }
                }
                .pickerStyle(.segmented)
                Text("The app icon follows the same setting.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Section("Scan & Privacy") {
                LabeledContent("Full Disk Access") {
                    HStack(spacing: 6) {
                        Image(systemName: accessSymbol)
                            .foregroundStyle(accessColor)
                            .accessibilityHidden(true)
                        Text(accessText)
                    }
                }
                if model.fullDiskAccess != .granted {
                    HStack {
                        Text("Without it, Mail, Messages, Safari and other protected folders are left out of the total.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                        Spacer()
                        Button("Open Privacy Settings…") { model.openFullDiskAccessSettings() }
                    }
                }
                LabeledContent("Analyzing", value: model.volumeDisplayName)
            }

            Section("Updates") {
                Toggle("Check for updates when Disker opens", isOn: $checksForUpdates)
                Text(
                    "Asks GitHub for the latest Disker release, and nothing else. Updates "
                        + "carry fixes for Debloat macOS when a macOS update changes what it relies on."
                )
                .font(.caption)
                .foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
        // Short enough to show whole, so it never scrolls. Sized to its content rather than a
        // fixed height, which left an empty band once Full Disk Access was on and its help
        // row went away.
        .scrollDisabled(true)
        .frame(width: 480)
        .fixedSize(horizontal: false, vertical: true)
        .onAppear { model.refreshFullDiskAccess() }
    }

    private var accessText: String {
        switch model.fullDiskAccess {
        case .granted: return "On"
        case .denied: return "Off"
        case .unknown: return "Couldn't check"
        }
    }

    private var accessSymbol: String {
        switch model.fullDiskAccess {
        case .granted: return "checkmark.circle.fill"
        case .denied: return "xmark.circle.fill"
        case .unknown: return "questionmark.circle.fill"
        }
    }

    private var accessColor: Color {
        switch model.fullDiskAccess {
        case .granted: return .green
        case .denied: return .orange
        case .unknown: return .secondary
        }
    }
}

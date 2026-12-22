import AppKit
import DiskerCore
import Observation
import SwiftUI

/// State behind the Clean Up page: one preview → review → confirm → run → done flow per Mole
/// operation, plus the lists Mole reads (protected paths, project folders, installed apps).
///
/// Mole runs only when the user asks. Nothing here starts it at launch or when a view
/// disappears; the only automatic thing is reading the last preview's figure from the cache.
///
/// Who may run, and against what, is decided by `MoleRunGate`: one preview at a time, no run
/// while a preview is in flight, and no run unless a finished, recent preview was taken
/// against the same options, apps and settings files as now. Every edit to those files voids
/// the previews it could change, and so does a change noticed on disk.
///
/// Every tool finishes here. Clean, Purge and Optimize run Mole; Installers and Uninstall are
/// carried out by Disker, which moves exactly the reviewed paths to the Trash. Anything that
/// needs an administrator goes through macOS's own password prompt, never a field of ours.
@MainActor
@Observable
final class CleanUpModel {

    enum Phase {
        /// Not previewed in this session.
        case idle
        case previewing(started: Date)
        case review(MolePreview)
        case running(RunProgress)
        case done(RunOutcome)
        case failed(MoleFailure, log: String)
    }

    struct RunProgress {
        let preview: MolePreview
        let started: Date
        var tally = MoleRunTally()
        /// The section Mole is working through, from its own output.
        var currentStep: String?
        var log = ""
        var isStopping = false
        /// Installers and Uninstall: the bytes and items chosen, which is what the bar
        /// measures against instead of the whole preview.
        var expectedBytes: UInt64?
        var expectedCount: Int?
        /// macOS is showing its password prompt, or the administrator step is running.
        var isWaitingForAdmin = false
        var adminResults: [AdminStepResult] = []

        /// Bytes removed so far against what the preview promised. Nil when the preview had
        /// no figure to measure against.
        var fraction: Double? {
            if let expectedCount, expectedCount > 0, (expectedBytes ?? 0) == 0 {
                return min(0.98, Double(tally.removedCount + tally.failedCount) / Double(expectedCount))
            }
            let expected = expectedBytes ?? preview.reclaimableBytes
            guard expected > 0 else { return nil }
            return min(0.98, Double(tally.removedBytes) / Double(expected))
        }
    }

    /// One administrator step and how it went.
    struct AdminStepResult: Identifiable, Hashable {
        enum Status: Hashable {
            case done
            case failed
            /// Didn't run, e.g. the password prompt was cancelled.
            case skipped(String)
        }
        let id: String
        let title: String
        let status: Status
    }

    /// Uninstall: Homebrew was asked to forget a cask whose app went to the Trash.
    struct HomebrewResult: Identifiable, Hashable {
        var id: String { token }
        let name: String
        let token: String
        /// Nil when Homebrew no longer lists it.
        let problem: String?
    }

    struct RunOutcome {
        let operation: MoleOperation
        let preview: MolePreview
        let tally: MoleRunTally
        let summary: MoleSummary?
        let started: Date
        let finished: Date
        let wasStopped: Bool
        let failure: MoleFailure?
        let log: String
        /// Installers and Uninstall: what Disker moved to the Trash, item by item.
        var removal: RemovalOutcome?
        var adminResults: [AdminStepResult] = []
        var homebrew: [HomebrewResult] = []

        /// What was freed: for a move to the Trash, the reviewed sizes of what moved; for
        /// Mole, its own closing line over Disker's tally. Nil when there is no evidence
        /// either way, which is not the same as nothing freed.
        var freedBytes: UInt64? {
            if let removal { return removal.movedBytes }
            if let end = tally.sessionEnd { return end.bytes }
            if let summary { return summary.bytes }
            return tally.hasEvidence ? tally.removedBytes : nil
        }

        var itemCount: Int? {
            if let removal { return removal.moved.count }
            if let end = tally.sessionEnd { return end.items }
            if let count = summary?.itemCount { return count }
            return tally.hasEvidence ? tally.removedCount : nil
        }

        var freedText: String { freedBytes?.formattedBytes ?? "an unknown amount" }
    }

    // MARK: - State

    var operation: MoleOperation = .clean
    private(set) var phases: [MoleOperation: Phase] = [:]
    var phase: Phase { phases[operation] ?? .idle }

    /// Why a preview was put aside, shown on the start page in place of it.
    private(set) var notices: [MoleOperation: String] = [:]
    var notice: String? { notices[operation] }

    /// Purge: include empty artifact folders. Changing it voids the preview it was taken with.
    var includeEmpty = false {
        didSet { if includeEmpty != oldValue { forget(.purge) } }
    }

    /// Uninstall: the apps chosen in the table, by path.
    var selectedAppPaths: Set<String> = [] {
        didSet { if selectedAppPaths != oldValue { forget(.uninstall) } }
    }

    /// Installers: the files ticked in the Review, by path. Set to the default with each
    /// preview; only paths that preview listed can be removed, whatever this holds.
    var installerSelection: Set<String> = []

    /// Uninstall: chosen apps that are open now, by name. They must quit first.
    private(set) var runningSelectedApps: [String] = []

    /// After an uninstall, the app list is read again when the user leaves the Done step.
    private var appsChangedByRun = false

    enum AppsState {
        case notLoaded
        case loading
        case loaded([MoleApp])
        case failed(MoleFailure)
    }
    private(set) var apps: AppsState = .notLoaded

    /// The whitelist's entries, for the editor. Empty both when there is no file and when it
    /// cannot be read; `whitelistProblem` says which.
    private(set) var whitelist: [String] = []
    /// Mole's whitelist as Mole applies it, or nil when the file cannot be read, in which
    /// case nothing may be described as protected or not.
    private(set) var whitelistMatcher: MoleWhitelist? = MoleWhitelist(entries: nil)
    private(set) var whitelistProblem: String?
    private(set) var purgePaths: [String] = []
    private(set) var purgePathsProblem: String?
    private(set) var history: [MoleHistory.Session] = []

    /// Whether the Mole binary was found the last time anyone looked.
    private(set) var isInstalled = true
    private(set) var version: String?

    /// The last clean preview's headline, shown in the sidebar and on the overview. From a
    /// preview in this session or, until there is one, from the cache with its age.
    private(set) var headline: MoleReport?
    private(set) var headlineCheckedAt: Date?

    /// Set after a run that changed the disk, so the page can offer to re-scan.
    var diskChangedSinceScan = false

    /// The confirmation every run goes through, raised by the Review's main button.
    var confirmingRun = false
    /// Clean's optional Terminal run, for system caches. Raised only through `requestHandoff()`.
    var confirmingHandoff = false
    var lastError: String?

    /// Called after Disker changes the whitelist, so recommendations can honour it.
    var onSettingsChanged: (() -> Void)?
    /// Called after a real Clean that may have emptied the Trash, which strands every undo
    /// that would restore from it.
    var onTrashMayHaveBeenEmptied: (() -> Void)?

    private let client = MoleClient()
    private(set) var gate = MoleRunGate()
    private var previewTask: Task<Void, Never>?
    private var runProcess: MoleProcess?
    /// Set by Stop during a move to the Trash; checked between items.
    private var removalStop: StopFlag?
    /// Cancels the password prompt, Homebrew or launchctl, whichever a run is waiting on.
    private var cancelHelper: (() -> Void)?
    private var logOffset: UInt64 = 0
    /// The settings files as last read, to notice a change made outside Disker.
    private var knownFingerprints: (whitelist: MoleConfigFile.Fingerprint?, purgePaths: MoleConfigFile.Fingerprint?)?

    var isRunning: Bool { gate.isRunning }
    /// A run is at its administrator steps: the password prompt, or a step running as root.
    var isWaitingForAdmin: Bool {
        guard let running = gate.runningOperation, case .running(let progress) = phases[running]
        else { return false }
        return progress.isWaitingForAdmin
    }
    /// Any preview, of any operation.
    var isPreviewing: Bool { gate.isPreviewing }
    /// A preview or a run is in flight, so the tool picker and settings stay put.
    /// Also true while a stopped preview's Mole is still exiting, so a new one never runs
    /// beside it.
    var isBusy: Bool { gate.isBusy || previewTask != nil }

    static let previewValidity = MoleRunGate.previewValidity

    // MARK: - Configuration

    func configuration(for operation: MoleOperation) -> MoleConfiguration {
        var configuration = MoleConfiguration(operation: operation)
        if operation == .purge { configuration.includeEmpty = includeEmpty }
        if operation == .uninstall {
            // Mole's own accepted names, one argument each.
            configuration.appNames = selectedApps.map(\.uninstallName)
        }
        return configuration
    }

    var selectedApps: [MoleApp] {
        guard case .loaded(let apps) = apps else { return [] }
        return apps.filter { selectedAppPaths.contains($0.path) }
    }

    private func appPaths(for operation: MoleOperation) -> [String] {
        operation == .uninstall ? selectedApps.map(\.path) : []
    }

    /// The authorization a run would need to match, read now.
    private func currentAuthorization(for operation: MoleOperation) throws -> MoleAuthorization {
        try MoleAuthorization.capture(
            configuration: configuration(for: operation), appPaths: appPaths(for: operation),
            generation: gate.generation)
    }

    /// An option for one operation changed: its finished preview no longer applies.
    private func forget(_ operation: MoleOperation) {
        gate.forget(operation)
        switch phases[operation] {
        case .review, .failed, .done:
            phases[operation] = .idle
        default:
            break
        }
    }

    /// Back to the start of the flow with a reason, e.g. after settings changed.
    private func setAside(_ operation: MoleOperation, because reason: String) {
        gate.forget(operation)
        if case .review = phases[operation] { phases[operation] = .idle }
        notices[operation] = reason
    }

    /// Back to the start of the flow, e.g. "Done" or "Back to Apps".
    func reset() {
        if case .running = phases[operation] { return }
        if case .previewing = phases[operation] { return }
        gate.forget(operation)
        phases[operation] = .idle
        if operation == .uninstall, appsChangedByRun {
            appsChangedByRun = false
            selectedAppPaths = []
            loadApps(force: true)
        }
    }

    // MARK: - Cached headline

    /// Reads the last preview's figure from disk. Never runs Mole.
    func loadCachedHeadline() {
        guard headline == nil, let entry = MoleReportCache.shared.load() else { return }
        headline = entry.report
        headlineCheckedAt = entry.checkedAt
    }

    // MARK: - Preview

    func preview() {
        let operation = operation
        guard !isBusy else { return }
        if operation == .uninstall, selectedAppPaths.isEmpty { return }
        // Notices a change made outside Disker before the preview is stamped with the files.
        reloadConfigFiles()

        guard let ticket = gate.beginPreview(operation) else { return }
        let configuration = configuration(for: operation)
        let authorization: MoleAuthorization
        do {
            authorization = try MoleAuthorization.capture(
                configuration: configuration, appPaths: appPaths(for: operation),
                generation: ticket.generation)
        } catch {
            gate.cancelPreview()
            phases[operation] = .failed(.unreadable(error.localizedDescription), log: "")
            return
        }
        notices[operation] = nil
        phases[operation] = .previewing(started: Date())

        previewTask = Task { [weak self, client] in
            // Installers are found by Disker with Mole's rules; Mole's own command can only
            // show them in an interactive selector.
            let result = operation == .installer
                ? await client.installerPreview()
                : await client.preview(configuration)
            guard let self else { return }
            self.previewTask = nil
            let succeeded: MolePreview? = if case .success(let preview) = result { preview } else { nil }
            let accepted = self.gate.finishPreview(
                ticket, authorization: succeeded == nil ? nil : authorization,
                takenAt: succeeded?.takenAt ?? Date())
            guard accepted else {
                // Stopped, or settings changed while Mole was reading the disk. Either way
                // this result describes a run that will not happen.
                if self.gate.activePreview == nil, case .previewing = self.phases[operation] {
                    self.phases[operation] = .idle
                    if ticket.generation != self.gate.generation {
                        self.notices[operation] =
                            "Mole's settings changed during the preview, so it was discarded. Preview again."
                    }
                }
                return
            }
            switch result {
            case .success(let preview):
                if operation == .installer {
                    self.installerSelection = RemovalPlanner.defaultInstallerSelection(preview)
                }
                if operation == .uninstall { self.refreshRunningApps() }
                self.phases[operation] = .review(preview)
                self.isInstalled = true
                if operation == .clean {
                    self.headline = preview.report
                    self.headlineCheckedAt = preview.takenAt
                    MoleReportCache.shared.save(preview.report)
                }
                AccessibilityNotification.Announcement(
                    preview.isEmpty
                        ? "Preview finished. Nothing to remove."
                        : "Preview finished. \(preview.reclaimableBytes.formattedBytes) found."
                ).post()
            case .failure(let failure):
                if failure == .notInstalled { self.isInstalled = false }
                // A stopped preview goes back to the start: it never enables a run.
                self.phases[operation] = failure == .cancelled ? .idle : .failed(failure, log: "")
            }
        }
    }

    /// Stops whichever preview is running, whatever tool is showing.
    func stopPreview() {
        guard let ticket = gate.activePreview else { return }
        gate.cancelPreview()
        // Kept until Mole has actually exited; `isBusy` holds the next preview back until then.
        previewTask?.cancel()
        phases[ticket.operation] = .idle
    }

    /// The preview a run would act on, if it is still fit to act on. The final word is the
    /// gate's, immediately before the run, against the files as they are then.
    var runnablePreview: MolePreview? {
        guard case .review(let preview) = phase, preview.executionBlocker == nil,
            gate.authorized[operation] != nil,
            Date().timeIntervalSince(preview.takenAt) < Self.previewValidity
        else { return nil }
        switch operation {
        case .installer:
            guard !installerSelection.isEmpty else { return nil }
        case .uninstall:
            guard preview.coversApps(selectedApps.map(\.path)), runningSelectedApps.isEmpty else { return nil }
        case .clean, .purge, .optimize:
            break
        }
        return preview
    }

    /// Clean's preview, when it may go to Terminal for system caches.
    var handoffPreview: MolePreview? {
        guard operation == .clean, case .review(let preview) = phase, preview.executionBlocker == nil,
            gate.authorized[operation] != nil,
            Date().timeIntervalSince(preview.takenAt) < Self.previewValidity
        else { return nil }
        return preview
    }

    var previewExpired: Bool {
        guard case .review(let preview) = phase else { return false }
        return Date().timeIntervalSince(preview.takenAt) >= Self.previewValidity
    }

    /// Why the Review step cannot run, for its footer. Nil when it can.
    var reviewBlocker: String? {
        guard case .review(let preview) = phase else { return nil }
        if let problem = whitelistProblem { return problem }
        if let blocker = preview.executionBlocker { return blocker }
        switch operation {
        case .installer:
            if installerSelection.isEmpty { return "Select the installers to move to the Trash." }
        case .uninstall:
            if !preview.coversApps(selectedApps.map(\.path)) {
                return "Mole's plan doesn't list the apps you chose, so Disker won't remove anything."
            }
            if let running = runningSelectedApps.first {
                return runningSelectedApps.count == 1
                    ? "Quit \(running) before uninstalling it."
                    : "Quit \(runningSelectedApps.formatted(.list(type: .and))) before uninstalling them."
            }
        case .clean, .purge, .optimize:
            break
        }
        return nil
    }

    /// Uninstall: reads which chosen apps are open. Called when the Review opens and again
    /// immediately before a run.
    func refreshRunningApps() {
        let open = Set(NSWorkspace.shared.runningApplications.compactMap {
            $0.bundleURL.map { RemovalGuard.canonicalPath($0.path) }
        })
        let names = selectedApps.filter { open.contains(RemovalGuard.canonicalPath($0.path)) }.map(\.name)
        if names != runningSelectedApps { runningSelectedApps = names }
    }

    /// Asks the chosen apps that are open to quit, the way the Dock's Quit does: each can
    /// still ask to save, or decline.
    func quitRunningSelectedApps() {
        let paths = Set(selectedApps.map { RemovalGuard.canonicalPath($0.path) })
        for app in NSWorkspace.shared.runningApplications {
            guard let url = app.bundleURL, paths.contains(RemovalGuard.canonicalPath(url.path)) else { continue }
            app.terminate()
        }
        Task { [weak self] in
            for _ in 0..<10 {
                try? await Task.sleep(for: .milliseconds(500))
                guard let self else { return }
                self.refreshRunningApps()
                if self.runningSelectedApps.isEmpty { return }
            }
        }
    }

    /// Raises the confirmation, but only when the Review can run now.
    func requestRun() {
        if operation == .uninstall { refreshRunningApps() }
        guard runnablePreview != nil, reviewBlocker == nil else {
            if let reason = reviewBlocker { lastError = reason }
            return
        }
        confirmingRun = true
    }

    /// Checks the preview against the files as they are now. On a mismatch the preview is
    /// put aside with the reason, and the caller does nothing.
    private func authorize(_ operation: MoleOperation, handoff: Bool) -> MoleAuthorization? {
        let current: MoleAuthorization
        do {
            current = try currentAuthorization(for: operation)
        } catch {
            setAside(operation, because: error.localizedDescription)
            return nil
        }
        let refusal = handoff
            ? gate.authorizeHandoff(operation, current: current)
            : gate.beginRun(operation, current: current)
        if let refusal {
            switch refusal {
            case .previewInProgress, .runInProgress:
                lastError = refusal.explanation
            case .noPreview, .expired, .changed:
                setAside(operation, because: refusal.explanation)
            }
            return nil
        }
        return current
    }

    // MARK: - Running

    /// Starts the real run. Only reachable through the confirmation dialog, and only against a
    /// successful, recent preview of the same operation, options and settings files.
    func run() {
        let operation = operation
        if operation == .uninstall { refreshRunningApps() }
        guard let preview = runnablePreview, reviewBlocker == nil else { return }
        switch operation {
        case .clean, .purge:
            guard let arguments = configuration(for: operation).runArguments() else { return }
            guard authorize(operation, handoff: false) != nil else { return }
            phases[operation] = .running(RunProgress(preview: preview, started: Date()))
            startMole(operation, arguments: arguments)
        case .optimize:
            runOptimize(preview)
        case .installer, .uninstall:
            runRemoval(operation, preview: preview)
        }
    }

    /// Runs Mole for a phase already marked running.
    private func startMole(_ operation: MoleOperation, arguments: [String]) {
        guard case .running(let progress) = phases[operation] else { return }
        let started = progress.started
        let process: MoleProcess
        switch client.process(arguments: arguments) {
        case .success(let made): process = made
        case .failure(let failure):
            gate.endRun()
            phases[operation] = .failed(failure, log: "")
            return
        }
        runProcess = process

        let log = MoleActivityLog.current()
        logOffset = log.endOffset()

        // Mole's log is the progress source; its terminal output only names the section.
        let poller = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(400))
                guard !Task.isCancelled, let self else { return }
                await self.drainLog(log, for: operation)
            }
        }

        let deliver: @Sendable (String) -> Void = { [weak self] line in
            Task { @MainActor in self?.absorbOutput(line, for: operation) }
        }
        Task { [weak self] in
            let output: MoleProcess.Output?
            var launchError: String?
            do {
                output = try await process.run(onOutput: deliver)
            } catch {
                output = nil
                launchError = error.localizedDescription
            }
            // The poller may be mid-read; let it finish so its offset is the true one before
            // the final read picks up Mole's last lines and its session-end line.
            poller.cancel()
            await poller.value
            guard let self else { return }
            await self.drainLog(log, for: operation)
            self.finishRun(operation, output: output, launchError: launchError, started: started)
        }
    }

    // MARK: - Optimize

    /// Optimize: first the administrator steps Mole's preview announced, through macOS's
    /// password prompt; then Mole itself, which skips those steps without a terminal.
    private func runOptimize(_ preview: MolePreview) {
        let operation = MoleOperation.optimize
        guard let arguments = configuration(for: operation).runArguments() else { return }
        let steps = OptimizeAdminSteps.steps(in: preview.categories)
        guard authorize(operation, handoff: false) != nil else { return }
        var progress = RunProgress(preview: preview, started: Date())
        progress.isWaitingForAdmin = !steps.isEmpty
        phases[operation] = .running(progress)
        guard !steps.isEmpty else {
            startMole(operation, arguments: arguments)
            return
        }
        Task { [weak self] in
            let titles = steps.map(\.phrase).formatted(.list(type: .and))
            guard let result = await self?.runHelper({
                await AdminScript.run(
                    steps, prompt: "Disker needs an administrator to \(titles) for Optimize.")
            }), let self else { return }
            let results = Self.adminResults(for: steps, result)
            self.updateRunning(operation) {
                $0.isWaitingForAdmin = false
                $0.adminResults = results
            }
            guard case .running(let progress) = self.phases[operation] else { return }
            if progress.isStopping {
                self.finishRun(operation, output: nil, launchError: nil, started: progress.started, stoppedBeforeMole: true)
                return
            }
            self.startMole(operation, arguments: arguments)
        }
    }

    private static func adminResults(for steps: [AdminStep], _ result: AdminScript.RunResult) -> [AdminStepResult] {
        steps.enumerated().map { index, step in
            let status: AdminStepResult.Status
            switch result {
            case .finished(let results):
                switch results.indices.contains(index) ? results[index] : nil {
                case true?: status = .done
                case false?: status = .failed
                case nil: status = .skipped("It didn't run.")
                }
            case .cancelled:
                status = .skipped("The password prompt was cancelled.")
            case .stopped:
                status = .skipped("You stopped. If you had already entered the password, it may have run.")
            case .failed(let message):
                status = .skipped(message)
            }
            return AdminStepResult(id: step.id, title: step.title, status: status)
        }
    }

    // MARK: - Moving to the Trash

    /// Installers and Uninstall: moves exactly the reviewed paths to the Trash, then asks
    /// macOS for an administrator for any that need one, then (Uninstall) asks Homebrew to
    /// forget casks whose app went.
    private func runRemoval(_ operation: MoleOperation, preview: MolePreview) {
        let targets: [RemovalTarget]
        do {
            if operation == .installer {
                targets = try RemovalPlanner.installerTargets(preview: preview, selected: installerSelection)
            } else {
                targets = try RemovalPlanner.uninstallTargets(
                    preview: preview, appPaths: selectedApps.map(\.path),
                    ownBundlePath: Bundle.main.bundlePath)
            }
        } catch {
            lastError = error.explanation
            return
        }
        guard authorize(operation, handoff: false) != nil else { return }

        let started = Date()
        var progress = RunProgress(preview: preview, started: started)
        progress.expectedBytes = targets.reduce(UInt64(0)) { $0 &+ ($1.size ?? 0) }
        progress.expectedCount = targets.count
        phases[operation] = .running(progress)
        let stop = StopFlag()
        removalStop = stop
        let apps = operation == .uninstall ? selectedApps : []
        let identities = preview.identities

        Task { [weak self] in
            if operation == .uninstall {
                await self?.runHelper { await Self.unloadUserLaunchAgents(targets) }
            }
            let report: @Sendable (RemovalTarget, Bool) -> Void = { target, moved in
                Task { @MainActor in self?.absorbRemoval(target, moved: moved, for: operation) }
            }
            var outcome = await Task.detached(priority: .userInitiated) {
                RemovalExecutor.trash.run(
                    targets, identities: identities, isCancelled: { stop.isSet }, onProgress: report)
            }.value
            guard let self else { return }

            var adminResults: [AdminStepResult] = []
            if !outcome.needsAdmin.isEmpty {
                if stop.isSet {
                    outcome.notReached += outcome.needsAdmin
                } else {
                    adminResults = await self.moveAsAdministrator(&outcome, identities: identities, for: operation)
                }
                outcome.needsAdmin = []
            }

            var homebrew: [HomebrewResult] = []
            var homebrewStopped = false
            let movedPaths = Set(outcome.moved.map { RemovalGuard.canonicalPath($0.path) })
            for app in apps where app.isHomebrew && movedPaths.contains(RemovalGuard.canonicalPath(app.path)) {
                var problem: String? = "Stopped before Homebrew was asked."
                if !stop.isSet {
                    self.updateRunning(operation) { $0.currentStep = "Updating Homebrew's list for \(app.name)" }
                    let token = app.uninstallName
                    problem = await self.runHelper { await HomebrewCask.forget(token: token) }
                }
                if stop.isSet, problem != nil { homebrewStopped = true }
                homebrew.append(HomebrewResult(name: app.name, token: app.uninstallName, problem: problem))
            }
            self.finishRemoval(
                operation, outcome: outcome, adminResults: adminResults, homebrew: homebrew,
                homebrewStopped: homebrewStopped, started: started)
        }
    }

    /// The items only an administrator can move, through one macOS password prompt. Each is
    /// checked again first: still the file the preview saw, and not below a folder the user
    /// could swap while the prompt waits.
    private func moveAsAdministrator(
        _ outcome: inout RemovalOutcome, identities: [String: FileIdentity], for operation: MoleOperation
    ) async -> [AdminStepResult] {
        var allowed: [RemovalTarget] = []
        for target in outcome.needsAdmin {
            if let reason = RemovalGuard.adminRefusal(for: target.path) {
                outcome.failed.append(.init(target: target, reason: reason))
            } else if let before = identities[target.path], FileIdentity.capture(target.path) == before {
                allowed.append(target)
            } else {
                outcome.failed.append(.init(target: target, reason: "It changed after the preview."))
            }
        }
        guard !allowed.isEmpty else { return [] }
        updateRunning(operation) { $0.isWaitingForAdmin = true }
        let steps = AdminScript.trashSteps(
            for: allowed, trash: NSHomeDirectory() + "/.Trash", userID: getuid())
        let noun = allowed.count == 1 ? "1 item that belongs to the system" : "\(allowed.count) items that belong to the system"
        let result = await runHelper {
            await AdminScript.run(steps, prompt: "Disker needs an administrator to move \(noun) to the Trash.")
        }
        updateRunning(operation) { $0.isWaitingForAdmin = false }
        if result == .stopped {
            // The script's report is lost, so the disk says which items had already gone.
            for target in allowed {
                if FileIdentity.capture(target.path) == nil {
                    outcome.moved.append(target)
                    absorbRemoval(target, moved: true, for: operation)
                } else {
                    outcome.notReached.append(target)
                }
            }
            return []
        }
        let results = Self.adminResults(for: steps, result)
        for (target, step) in zip(allowed, results) {
            switch step.status {
            case .done:
                outcome.moved.append(target)
                absorbRemoval(target, moved: true, for: operation)
            case .failed:
                outcome.failed.append(.init(target: target, reason: "It couldn't be moved, even as an administrator."))
            case .skipped(let reason):
                outcome.failed.append(.init(target: target, reason: reason))
            }
        }
        return results
    }

    /// A user launch agent is unloaded before its file moves, as Mole does, so the job isn't
    /// left running from the Trash. Failures don't matter: most aren't loaded.
    private nonisolated static func unloadUserLaunchAgents(_ targets: [RemovalTarget]) async {
        let agents = NSHomeDirectory() + "/Library/LaunchAgents/"
        for target in targets where target.path.hasPrefix(agents) && target.path.hasSuffix(".plist") && !target.needsAdmin {
            if Task.isCancelled { return }
            let process = MoleProcess(
                executable: "/bin/launchctl", arguments: ["bootout", "gui/\(getuid())", target.path],
                environment: ["PATH": "/usr/bin:/bin"], workingDirectory: "/")
            _ = try? await process.run()
        }
    }

    private func absorbRemoval(_ target: RemovalTarget, moved: Bool, for operation: MoleOperation) {
        updateRunning(operation) { progress in
            if moved {
                progress.tally.removedCount += 1
                progress.tally.removedBytes &+= target.size ?? 0
                progress.tally.lastPath = target.path
            } else {
                progress.tally.failedCount += 1
            }
            progress.currentStep = target.group
        }
    }

    private func finishRemoval(
        _ operation: MoleOperation, outcome: RemovalOutcome, adminResults: [AdminStepResult],
        homebrew: [HomebrewResult], homebrewStopped: Bool, started: Date
    ) {
        removalStop = nil
        gate.endRun()
        guard case .running(let progress) = phases[operation] else { return }
        var result = RunOutcome(
            operation: operation, preview: progress.preview, tally: progress.tally, summary: nil,
            started: started, finished: Date(), wasStopped: !outcome.notReached.isEmpty || homebrewStopped,
            failure: nil, log: Self.removalLog(outcome, homebrew: homebrew))
        result.removal = outcome
        result.adminResults = adminResults
        result.homebrew = homebrew
        phases[operation] = .done(result)
        if !outcome.moved.isEmpty {
            diskChangedSinceScan = true
            if operation == .uninstall { appsChangedByRun = true }
        }
        AccessibilityNotification.Announcement(
            "Moved \(outcome.moved.count) items to the Trash."
                + (outcome.failed.isEmpty ? "" : " \(outcome.failed.count) couldn't be moved.")
        ).post()
    }

    private static func removalLog(_ outcome: RemovalOutcome, homebrew: [HomebrewResult]) -> String {
        var lines = outcome.moved.map { "Moved to Trash  \($0.path)" }
        lines += outcome.failed.map { "Not moved  \($0.target.path) — \($0.reason)" }
        lines += outcome.notReached.map { "Not reached  \($0.path)" }
        lines += homebrew.map { "Homebrew  \($0.token): \($0.problem ?? "forgotten")" }
        return lines.joined(separator: "\n")
    }

    private func drainLog(_ log: MoleActivityLog, for operation: MoleOperation) async {
        let offset = logOffset
        let (lines, next) = await Task.detached { log.read(from: offset) }.value
        logOffset = next
        guard !lines.isEmpty else { return }
        updateRunning(operation) { $0.tally.absorb(lines, command: operation.logTag) }
    }

    private func updateRunning(_ operation: MoleOperation, _ change: (inout RunProgress) -> Void) {
        guard case .running(var progress) = phases[operation] else { return }
        change(&progress)
        phases[operation] = .running(progress)
    }

    private func absorbOutput(_ rawLine: String, for operation: MoleOperation) {
        let line = ANSIStripper.plainText(rawLine)
        updateRunning(operation) { progress in
            progress.log += line + "\n"
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if let first = trimmed.first, MoleOutputParser.sectionMarkers.contains(first) {
                progress.currentStep = trimmed.dropFirst().trimmingCharacters(in: .whitespaces)
            }
        }
    }

    private func finishRun(
        _ operation: MoleOperation, output: MoleProcess.Output?, launchError: String?, started: Date,
        stoppedBeforeMole: Bool = false
    ) {
        runProcess = nil
        gate.endRun()
        guard case .running(let progress) = phases[operation] else { return }
        let text = ANSIStripper.plainText(output.map { $0.stdout + "\n" + $0.stderr } ?? "")

        var failure: MoleFailure?
        if let launchError {
            failure = .launchFailed(launchError)
        } else if let output, !output.wasStopped, output.termination != .exited(0) {
            let status: Int32
            if case .exited(let code) = output.termination { status = code } else { status = -1 }
            failure = .exited(status: status, message: MoleFailureText.tail(output.stderr.isEmpty ? text : ANSIStripper.plainText(output.stderr)))
        }

        let neverStarted = output?.termination == .notStarted || stoppedBeforeMole
        var outcome = RunOutcome(
            operation: operation, preview: progress.preview, tally: progress.tally,
            summary: operation == .optimize ? nil : MoleOutputParser.summary(in: text),
            started: started, finished: Date(),
            wasStopped: output?.wasStopped ?? stoppedBeforeMole, failure: failure,
            // The process's own output is complete; the live log can miss its last lines.
            log: text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? progress.log : text)
        outcome.adminResults = progress.adminResults
        phases[operation] = .done(outcome)

        // Something may have been removed even if the run then failed or was stopped, and an
        // unknown figure is treated as "maybe".
        let mayHaveChanged = !neverStarted && operation != .optimize
            && (outcome.freedBytes.map { $0 > 0 } ?? true || outcome.tally.removedCount > 0 || failure == nil)
        if mayHaveChanged {
            diskChangedSinceScan = true
            if operation == .clean {
                MoleReportCache.shared.clear()
                headline = nil
                headlineCheckedAt = nil
                clearUndoUnlessTrashIsProtected()
            }
        }
        AccessibilityNotification.Announcement(
            operation == .optimize
                ? (failure == nil ? "Optimize finished." : "Mole stopped with an error.")
                : outcome.wasStopped
                    ? "Stopped. \(outcome.freedText) freed."
                    : failure == nil
                        ? "Finished. \(outcome.freedText) freed."
                        : "Mole stopped with an error."
        ).post()
        Task { await loadHistory() }
    }

    /// Runs the password prompt, Homebrew or launchctl so that Stop can cancel it.
    private func runHelper<Result: Sendable>(
        _ work: @escaping @Sendable () async -> Result
    ) async -> Result {
        let task = Task { await work() }
        cancelHelper = { task.cancel() }
        defer { cancelHelper = nil }
        if let running = gate.runningOperation, case .running(let progress) = phases[running],
            progress.isStopping
        {
            task.cancel()
        }
        return await task.value
    }

    /// Stops the real run, whichever tool is showing. A move to the Trash stops after the
    /// item in hand; a password prompt closes, and Homebrew is interrupted.
    func stopRun() {
        guard let running = gate.runningOperation else { return }
        updateRunning(running) { $0.isStopping = true }
        runProcess?.stop()
        removalStop?.set()
        cancelHelper?()
    }

    /// Stops a run in progress, for when the app quits.
    func terminateForQuit() {
        runProcess?.stop()
        removalStop?.set()
        cancelHelper?()
        stopPreview()
    }

    // MARK: - Clean in Terminal

    /// Raises the confirmation for Clean's optional Terminal run, the one way to include
    /// system caches: Mole asks for the administrator password there itself.
    func requestHandoff() {
        guard handoffPreview != nil else {
            if let reason = reviewBlocker { lastError = reason }
            return
        }
        confirmingHandoff = true
    }

    /// Opens Clean in Terminal, where Mole asks for the administrator password itself.
    func handOffToTerminal() {
        let operation = operation
        guard operation == .clean, let preview = handoffPreview else { return }
        guard let binary = client.locateBinary() else {
            isInstalled = false
            return
        }
        guard let authorization = authorize(operation, handoff: true) else { return }
        let configuration = configuration(for: operation)
        let command = configuration.commandLine(
            binary: binary, arguments: configuration.terminalArguments())
        let script = MoleHandoff.script(
            command: command, authorization: authorization, takenAt: preview.takenAt)
        let url: URL
        do {
            url = try MoleHandoff.write(script)
        } catch {
            lastError = "Couldn't prepare the Terminal command: \(error.localizedDescription)"
            return
        }
        let terminal = URL(fileURLWithPath: "/System/Applications/Utilities/Terminal.app")
        NSWorkspace.shared.open(
            [url], withApplicationAt: terminal, configuration: NSWorkspace.OpenConfiguration()
        ) { [weak self] _, error in
            guard let error else { return }
            Task { @MainActor [weak self] in
                self?.lastError = "Couldn't open Terminal: \(error.localizedDescription)"
            }
        }
        // The preview is spent: whatever Terminal does next, it no longer describes the disk.
        phases[operation] = .idle
        notices[operation] = "Handed to Terminal. Preview again after Mole finishes there."
        diskChangedSinceScan = true
        // A Clean in Terminal can empty the Trash just like one run here, so the same
        // bookkeeping applies: Disker's undo entries may point at files that are gone,
        // and the cached figure describes a disk that is about to change.
        headline = nil
        clearUndoUnlessTrashIsProtected()
    }

    /// Clean empties the Trash unless the whitelist protects it. When the whitelist can't be
    /// read, assume it was emptied.
    private func clearUndoUnlessTrashIsProtected() {
        if !isProtected(NSHomeDirectory() + "/.Trash") { onTrashMayHaveBeenEmptied?() }
    }

    /// The command a handoff would run, for showing before it does.
    func terminalCommand() -> String {
        let configuration = configuration(for: operation)
        return configuration.commandLine(arguments: configuration.terminalArguments())
    }

    // MARK: - Apps

    func loadApps(force: Bool = false) {
        if case .loading = apps { return }
        if case .loaded = apps, !force { return }
        apps = .loading
        Task { [client] in
            switch await client.installedApps() {
            case .success(let list):
                // Never Disker itself, and never a name Mole would read as an option.
                let offered = MoleApp.offerable(
                    list, excludingBundleID: Bundle.main.bundleIdentifier,
                    path: Bundle.main.bundlePath)
                apps = .loaded(offered.sorted {
                    $0.name.localizedStandardCompare($1.name) == .orderedAscending
                })
                // A selection can only name apps that are still in the list.
                let available = Set(offered.map(\.path))
                let pruned = selectedAppPaths.intersection(available)
                if pruned != selectedAppPaths { selectedAppPaths = pruned }
                isInstalled = true
            case .failure(let failure):
                if failure == .notInstalled { isInstalled = false }
                apps = .failed(failure)
                if !selectedAppPaths.isEmpty { selectedAppPaths = [] }
            }
        }
    }

    // MARK: - Mole's lists

    /// Reads both lists. A change found on disk since the last read voids every preview,
    /// since Mole will act on the file as it is now.
    func reloadConfigFiles() {
        reload(adoptingChanges: false)
    }

    private func reload(adoptingChanges: Bool) {
        var fingerprints: (whitelist: MoleConfigFile.Fingerprint?, purgePaths: MoleConfigFile.Fingerprint?) = (nil, nil)
        do {
            let contents = try MoleConfigFile(kind: .whitelist).read()
            whitelist = contents.entries
            whitelistMatcher = MoleWhitelist(entries: contents.exists ? contents.entries : nil)
            whitelistProblem = nil
            fingerprints.whitelist = contents.fingerprint
        } catch {
            whitelist = []
            whitelistMatcher = nil
            whitelistProblem = error.localizedDescription
        }
        do {
            let contents = try MoleConfigFile(kind: .purgePaths).read()
            purgePaths = contents.entries
            purgePathsProblem = nil
            fingerprints.purgePaths = contents.fingerprint
        } catch {
            purgePaths = []
            purgePathsProblem = error.localizedDescription
        }
        defer { knownFingerprints = fingerprints }
        guard !adoptingChanges, let known = knownFingerprints,
            known.whitelist != fingerprints.whitelist || known.purgePaths != fingerprints.purgePaths
        else { return }
        settingsChanged(keeping: nil, refreshed: nil,
            reason: "Mole's settings changed outside Disker, so the preview was put aside. Preview again.")
        onSettingsChanged?()
    }

    /// Bumps the gate's generation and puts aside every finished preview except `keeping`.
    /// A preview in flight is dropped when it finishes.
    private func settingsChanged(keeping: MoleOperation?, refreshed: MoleAuthorization?, reason: String) {
        gate.settingsChanged(keeping: keeping, refreshed: refreshed)
        for (operation, phase) in phases where operation != keeping {
            if case .review = phase { setAside(operation, because: reason) }
        }
    }

    /// Whether the shared matcher says Mole would leave `path` alone. False when the
    /// whitelist cannot be read; the page says so separately.
    func isProtected(_ path: String) -> Bool {
        whitelistMatcher?.protects(path) ?? false
    }

    private var editsBlockedReason: String? {
        isRunning ? "Wait for Mole to finish before changing its settings." : nil
    }

    /// Adds a path to Mole's whitelist. Mole re-reads it on every run.
    ///
    /// `listedInPreview` is the one edit that may keep a preview: protecting a row the
    /// current Review lists can only shrink what runs. The preview is re-stamped with the new
    /// file only if nothing else changed since it was taken.
    func protect(_ path: String, listedInPreview: Bool = false) {
        if let reason = editsBlockedReason { lastError = reason; return }
        let operation = operation
        var keep: MoleOperation?
        if listedInPreview, case .review = phases[operation], let entry = gate.authorized[operation],
            let before = try? currentAuthorization(for: operation),
            entry.authorization.whitelist == before.whitelist,
            entry.authorization.purgePaths == before.purgePaths,
            entry.authorization.configuration == before.configuration,
            entry.authorization.appPaths == before.appPaths
        {
            keep = operation
        }
        let changed: Bool
        do {
            changed = try MoleConfigFile(kind: .whitelist).add(path)
        } catch {
            lastError = "Couldn't update Mole's settings: \(error.localizedDescription)"
            reloadConfigFiles()
            return
        }
        guard changed else { return }
        let refreshed = keep.flatMap { try? currentAuthorization(for: $0) }
        settingsChanged(
            keeping: refreshed == nil ? nil : keep, refreshed: refreshed,
            reason: "Protected locations changed, so the preview was put aside. Preview again.")
        reload(adoptingChanges: true)
        onSettingsChanged?()
    }

    func unprotect(_ entry: String) {
        edit(.whitelist, reason: "Protected locations changed, so the preview was put aside. Preview again.") {
            try $0.remove(entry)
        }
    }

    func addPurgePath(_ path: String) {
        edit(.purgePaths, reason: "Project folders changed, so the preview was put aside. Preview again.") {
            try $0.add(path)
        }
    }

    func removePurgePath(_ path: String) {
        edit(.purgePaths, reason: "Project folders changed, so the preview was put aside. Preview again.") {
            try $0.remove(path)
        }
    }

    private func edit(
        _ kind: MoleConfigFile.Kind, reason: String, _ change: (MoleConfigFile) throws -> Bool
    ) {
        if let blocked = editsBlockedReason { lastError = blocked; return }
        let changed: Bool
        do {
            changed = try change(MoleConfigFile(kind: kind))
        } catch {
            lastError = "Couldn't update Mole's settings: \(error.localizedDescription)"
            reloadConfigFiles()
            return
        }
        guard changed else { return }
        settingsChanged(keeping: nil, refreshed: nil, reason: reason)
        reload(adoptingChanges: true)
        if kind == .whitelist { onSettingsChanged?() }
    }

    // MARK: - History

    func loadHistory() async {
        guard case .success(let history) = await client.history(limit: 40) else { return }
        self.history = Array(history.sessions.filter(\.isRealRun).prefix(6))
    }

    func checkInstallation() {
        MoleClient.forgetLocation()
        isInstalled = client.locateBinary() != nil
        guard isInstalled else { return }
        Task { [client] in version = await client.version() }
    }
}

/// A stop request shared with the background task that moves files.
final class StopFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false

    var isSet: Bool {
        lock.lock()
        defer { lock.unlock() }
        return value
    }

    func set() {
        lock.lock()
        value = true
        lock.unlock()
    }
}

enum MoleFailureText {
    static func tail(_ text: String, lines: Int = 4) -> String {
        text.split(separator: "\n")
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty && !$0.allSatisfy { $0 == "=" } }
            .suffix(lines)
            .joined(separator: "\n")
    }
}

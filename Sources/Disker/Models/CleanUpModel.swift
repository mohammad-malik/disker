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
/// Who may run Mole, and against what, is decided by `MoleRunGate`: one preview at a time, no
/// run while a preview is in flight, and no run or Terminal handoff unless a finished, recent
/// preview was taken against the same options, apps and settings files as now. Every edit to
/// those files voids the previews it could change, and so does a change noticed on disk.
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

        /// Bytes removed so far against what the preview promised. Nil when the preview had
        /// no figure to measure against.
        var fraction: Double? {
            let expected = preview.reclaimableBytes
            guard expected > 0 else { return nil }
            return min(0.98, Double(tally.removedBytes) / Double(expected))
        }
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

        /// What Mole says it freed, preferring its own closing line over Disker's tally. Nil
        /// when there is no evidence either way, which is not the same as nothing freed.
        var freedBytes: UInt64? {
            if let end = tally.sessionEnd { return end.bytes }
            if let summary { return summary.bytes }
            return tally.hasEvidence ? tally.removedBytes : nil
        }

        var itemCount: Int? {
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

    /// The destructive confirmation, raised by "Clean…" / "Delete…".
    var confirmingRun = false
    /// The Terminal handoff confirmation. Raised only through `requestHandoff()`.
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
    private var logOffset: UInt64 = 0
    /// The settings files as last read, to notice a change made outside Disker.
    private var knownFingerprints: (whitelist: MoleConfigFile.Fingerprint?, purgePaths: MoleConfigFile.Fingerprint?)?

    var isRunning: Bool { gate.isRunning }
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
            let result = await client.preview(configuration)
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
        guard operation.runsInApp, case .review(let preview) = phase,
            preview.executionBlocker == nil, gate.authorized[operation] != nil,
            Date().timeIntervalSince(preview.takenAt) < Self.previewValidity
        else { return nil }
        return preview
    }

    /// The same, for the operations that finish in Terminal.
    var handoffPreview: MolePreview? {
        guard case .review(let preview) = phase, preview.executionBlocker == nil,
            gate.authorized[operation] != nil,
            Date().timeIntervalSince(preview.takenAt) < Self.previewValidity
        else { return nil }
        if operation == .uninstall, !preview.coversApps(selectedApps.map(\.path)) { return nil }
        return preview
    }

    var previewExpired: Bool {
        guard case .review(let preview) = phase else { return false }
        return Date().timeIntervalSince(preview.takenAt) >= Self.previewValidity
    }

    /// Why the Review step cannot run or hand off, for its footer. Nil when it can.
    var reviewBlocker: String? {
        guard case .review(let preview) = phase else { return nil }
        if let problem = whitelistProblem { return problem }
        if let blocker = preview.executionBlocker { return blocker }
        if operation == .uninstall, !preview.coversApps(selectedApps.map(\.path)) {
            return "Mole's plan doesn't list the apps you chose, so Disker won't hand it to Terminal."
        }
        return nil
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
        guard runnablePreview != nil, let arguments = configuration(for: operation).runArguments()
        else { return }
        guard case .review(let preview) = phases[operation] else { return }
        guard authorize(operation, handoff: false) != nil else { return }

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
        let started = Date()
        phases[operation] = .running(RunProgress(preview: preview, started: started))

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
        _ operation: MoleOperation, output: MoleProcess.Output?, launchError: String?, started: Date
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

        let neverStarted = output?.termination == .notStarted
        let outcome = RunOutcome(
            operation: operation, preview: progress.preview, tally: progress.tally,
            summary: MoleOutputParser.summary(in: text), started: started, finished: Date(),
            wasStopped: output?.wasStopped ?? false, failure: failure,
            // The process's own output is complete; the live log can miss its last lines.
            log: text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? progress.log : text)
        phases[operation] = .done(outcome)

        // Something may have been removed even if the run then failed or was stopped, and an
        // unknown figure is treated as "maybe".
        let mayHaveChanged = !neverStarted
            && (outcome.freedBytes.map { $0 > 0 } ?? true || outcome.tally.removedCount > 0 || failure == nil)
        if mayHaveChanged {
            diskChangedSinceScan = true
            if operation == .clean {
                MoleReportCache.shared.clear()
                headline = nil
                headlineCheckedAt = nil
                let trash = NSHomeDirectory() + "/.Trash"
                if whitelistMatcher?.protects(trash) != true { onTrashMayHaveBeenEmptied?() }
            }
        }
        AccessibilityNotification.Announcement(
            outcome.wasStopped
                ? "Stopped. \(outcome.freedText) freed."
                : failure == nil
                    ? "Finished. \(outcome.freedText) freed."
                    : "Mole stopped with an error."
        ).post()
        Task { await loadHistory() }
    }

    /// Stops the real run, whichever tool is showing.
    func stopRun() {
        guard let running = gate.runningOperation else { return }
        updateRunning(running) { $0.isStopping = true }
        runProcess?.stop()
    }

    /// Stops a run in progress, for when the app quits.
    func terminateForQuit() {
        runProcess?.stop()
        stopPreview()
    }

    // MARK: - Terminal handoff

    /// Raises the handoff confirmation, but only for a preview that could be handed off now.
    func requestHandoff() {
        guard handoffPreview != nil else {
            if let reason = reviewBlocker { lastError = reason }
            return
        }
        confirmingHandoff = true
    }

    /// Opens the real run in Terminal, where Mole asks its own questions.
    func handOffToTerminal() {
        let operation = operation
        guard let preview = handoffPreview else { return }
        guard let binary = client.locateBinary() else {
            isInstalled = false
            return
        }
        guard let authorization = authorize(operation, handoff: true) else { return }
        let configuration = configuration(for: operation)
        let command = configuration.commandLine(
            binary: binary, arguments: configuration.terminalArguments())
        let script = MoleHandoff.script(
            operation: operation, command: command, authorization: authorization,
            takenAt: preview.takenAt)
        let url: URL
        do {
            url = try MoleHandoff.write(script, operation: operation)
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
        if operation == .clean {
            headline = nil
            onTrashMayHaveBeenEmptied?()
        }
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

enum MoleFailureText {
    static func tail(_ text: String, lines: Int = 4) -> String {
        text.split(separator: "\n")
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty && !$0.allSatisfy { $0 == "=" } }
            .suffix(lines)
            .joined(separator: "\n")
    }
}

import AppKit
import DiskerCore
import Observation
import SwiftUI

/// State behind the Clean Up page: one preview → review → confirm → run → done flow per Mole
/// operation, plus the lists Mole reads (protected paths, project folders, installed apps).
///
/// Mole runs only when the user asks. Nothing here starts it at launch or when a view
/// disappears; the only automatic thing is reading the last preview's figure from the cache.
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

        /// What Mole says it freed, preferring its own closing line over Disker's tally.
        var freedBytes: UInt64 {
            tally.sessionEnd?.bytes ?? summary?.bytes ?? tally.removedBytes
        }

        var itemCount: Int {
            tally.sessionEnd?.items ?? summary?.itemCount ?? tally.removedCount
        }
    }

    // MARK: - State

    var operation: MoleOperation = .clean
    private(set) var phases: [MoleOperation: Phase] = [:]
    var phase: Phase { phases[operation] ?? .idle }

    /// Purge: include empty artifact folders. Changing it voids the preview it was taken with.
    var includeEmpty = false {
        didSet { if includeEmpty != oldValue { invalidate(.purge) } }
    }

    /// Uninstall: the apps chosen in the table, by path.
    var selectedAppPaths: Set<String> = [] {
        didSet { if selectedAppPaths != oldValue { invalidate(.uninstall) } }
    }

    enum AppsState {
        case notLoaded
        case loading
        case loaded([MoleApp])
        case failed(MoleFailure)
    }
    private(set) var apps: AppsState = .notLoaded

    private(set) var whitelist: [String] = []
    private(set) var purgePaths: [String] = []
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
    /// The Terminal handoff confirmation.
    var confirmingHandoff = false
    var lastError: String?

    private let client = MoleClient()
    private var previewTask: Task<Void, Never>?
    private var runProcess: MoleProcess?
    private var logOffset: UInt64 = 0

    var isRunning: Bool {
        phases.values.contains { if case .running = $0 { return true } else { return false } }
    }

    var isPreviewing: Bool {
        if case .previewing = phase { return true }
        return false
    }

    /// A preview older than this is not run against. Disk contents move, and the user should
    /// be confirming what Mole is about to do now, not what it would have done this morning.
    static let previewValidity: TimeInterval = 15 * 60

    // MARK: - Configuration

    func configuration(for operation: MoleOperation) -> MoleConfiguration {
        var configuration = MoleConfiguration(operation: operation)
        configuration.includeEmpty = includeEmpty
        if operation == .uninstall, case .loaded(let apps) = apps {
            // Mole's own accepted names, one argument each.
            configuration.appNames = apps.filter { selectedAppPaths.contains($0.path) }
                .map(\.uninstallName)
        }
        return configuration
    }

    var selectedApps: [MoleApp] {
        guard case .loaded(let apps) = apps else { return [] }
        return apps.filter { selectedAppPaths.contains($0.path) }
    }

    private func invalidate(_ operation: MoleOperation) {
        switch phases[operation] {
        case .review, .failed, .done:
            phases[operation] = .idle
        default:
            break
        }
    }

    /// Back to the start of the flow, e.g. "Done" or "Back to Apps".
    func reset() {
        guard !isRunning || !(phaseIsRunning(operation)) else { return }
        phases[operation] = .idle
    }

    private func phaseIsRunning(_ operation: MoleOperation) -> Bool {
        if case .running = phases[operation] { return true }
        return false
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
        guard !isRunning, !isPreviewing else { return }
        if operation == .uninstall, selectedAppPaths.isEmpty { return }
        phases[operation] = .previewing(started: Date())
        let configuration = configuration(for: operation)
        previewTask = Task { [weak self, client] in
            let result = await client.preview(configuration)
            guard let self else { return }
            switch result {
            case .success(let preview):
                self.phases[operation] = .review(preview)
                self.isInstalled = true
                if operation == .clean {
                    self.headline = preview.report
                    self.headlineCheckedAt = preview.takenAt
                    MoleReportCache.shared.save(preview.report)
                }
                self.reloadConfigFiles()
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

    func stopPreview() {
        previewTask?.cancel()
        previewTask = nil
    }

    /// The preview a run would act on, if it is still fit to act on.
    var runnablePreview: MolePreview? {
        guard operation.runsInApp, case .review(let preview) = phase, !preview.isEmpty,
            Date().timeIntervalSince(preview.takenAt) < Self.previewValidity
        else { return nil }
        return preview
    }

    var previewExpired: Bool {
        guard case .review(let preview) = phase else { return false }
        return Date().timeIntervalSince(preview.takenAt) >= Self.previewValidity
    }

    // MARK: - Running

    /// Starts the real run. Only reachable through the confirmation dialog, and only against a
    /// successful, recent preview of the same operation and options.
    func run() {
        guard let preview = runnablePreview, !isRunning,
            let arguments = configuration(for: operation).runArguments()
        else { return }
        let operation = operation

        let process: MoleProcess
        switch client.process(arguments: arguments) {
        case .success(let made): process = made
        case .failure(let failure):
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
                guard let self else { return }
                let offset = self.logOffset
                let (lines, next) = await Task.detached { log.read(from: offset) }.value
                self.logOffset = next
                guard !lines.isEmpty else { continue }
                self.updateRunning(operation) { $0.tally.absorb(lines, command: operation.logTag) }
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
            poller.cancel()
            guard let self else { return }
            // Whatever Mole wrote after the last poll, including its session-end line.
            let offset = self.logOffset
            let (lines, _) = await Task.detached { log.read(from: offset) }.value
            self.updateRunning(operation) { $0.tally.absorb(lines, command: operation.logTag) }
            self.finishRun(operation, output: output, launchError: launchError, started: started)
        }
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

        let outcome = RunOutcome(
            operation: operation, preview: progress.preview, tally: progress.tally,
            summary: MoleOutputParser.summary(in: text), started: started, finished: Date(),
            wasStopped: output?.wasStopped ?? false, failure: failure,
            log: progress.log.isEmpty ? text : progress.log)
        phases[operation] = .done(outcome)

        // Something may have been removed even if the run then failed or was stopped.
        if outcome.tally.removedCount > 0 || outcome.freedBytes > 0 || failure == nil {
            diskChangedSinceScan = true
            if operation == .clean {
                MoleReportCache.shared.clear()
                headline = nil
                headlineCheckedAt = nil
            }
        }
        AccessibilityNotification.Announcement(
            outcome.wasStopped
                ? "Stopped. \(outcome.freedBytes.formattedBytes) freed."
                : failure == nil
                    ? "Finished. \(outcome.freedBytes.formattedBytes) freed."
                    : "Mole stopped with an error."
        ).post()
        Task { await loadHistory() }
    }

    func stopRun() {
        updateRunning(operation) { $0.isStopping = true }
        runProcess?.stop()
    }

    /// Stops a run in progress, for when the app quits.
    func terminateForQuit() {
        runProcess?.stop()
        previewTask?.cancel()
    }

    // MARK: - Terminal handoff

    /// Opens the real run in Terminal, where Mole asks its own questions.
    ///
    /// A `.command` file rather than AppleScript: opening a document in Terminal needs no
    /// Automation permission, which an earlier AppleScript handoff did and silently hung on.
    func handOffToTerminal(arguments: [String]? = nil) {
        guard let binary = client.locateBinary() else {
            isInstalled = false
            return
        }
        let configuration = configuration(for: operation)
        let command = configuration.commandLine(
            binary: binary, arguments: arguments ?? configuration.terminalArguments())
        let script = """
            #!/bin/zsh
            clear
            print -P "%BDisker handed this to Mole.%b Mole asks before it changes anything."
            print ""
            \(command)
            print ""
            print "You can close this window. Re-scan in Disker to see the change."

            """
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("Disker Mole \(operation.rawValue).command")
        do {
            try script.write(to: url, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: url.path)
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
        diskChangedSinceScan = true
    }

    /// The command a handoff would run, for showing before it does.
    func terminalCommand(arguments: [String]? = nil) -> String {
        let configuration = configuration(for: operation)
        return configuration.commandLine(arguments: arguments ?? configuration.terminalArguments())
    }

    // MARK: - Apps

    func loadApps(force: Bool = false) {
        if case .loading = apps { return }
        if case .loaded = apps, !force { return }
        apps = .loading
        Task { [client] in
            switch await client.installedApps() {
            case .success(let list):
                apps = .loaded(list.sorted {
                    $0.name.localizedStandardCompare($1.name) == .orderedAscending
                })
                isInstalled = true
            case .failure(let failure):
                if failure == .notInstalled { isInstalled = false }
                apps = .failed(failure)
            }
        }
    }

    // MARK: - Mole's lists

    func reloadConfigFiles() {
        whitelist = MoleConfigFile(kind: .whitelist).entries()
        purgePaths = MoleConfigFile(kind: .purgePaths).entries()
    }

    func isProtected(_ path: String) -> Bool {
        let file = MoleConfigFile(kind: .whitelist)
        return file.contains(path: path)
    }

    /// Adds a path to Mole's whitelist. Mole re-reads it on every run, so the next Clean or
    /// Purge leaves the path alone even though this preview listed it.
    func protect(_ path: String) {
        edit(path) { try MoleConfigFile(kind: .whitelist).add($0) }
    }

    func unprotect(_ entry: String) {
        edit(entry) { try MoleConfigFile(kind: .whitelist).remove($0) }
    }

    func addPurgePath(_ path: String) {
        edit(path) { try MoleConfigFile(kind: .purgePaths).add($0) }
        invalidate(.purge)
    }

    func removePurgePath(_ path: String) {
        edit(path) { try MoleConfigFile(kind: .purgePaths).remove($0) }
        invalidate(.purge)
    }

    private func edit(_ entry: String, _ change: (String) throws -> Bool) {
        do {
            _ = try change(entry)
        } catch {
            lastError = "Couldn't update Mole's settings: \(error.localizedDescription)"
        }
        reloadConfigFiles()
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

import Foundation

/// Why a Mole request produced no usable answer. Each case reads differently on screen, and
/// none of them may ever be shown as "0 bytes to clean".
public enum MoleFailure: Error, Sendable, Equatable {
    /// No Mole binary in the usual places.
    case notInstalled
    /// The binary is there but could not be started.
    case launchFailed(String)
    /// Mole ran and exited unsuccessfully. `message` is the tail of what it printed.
    case exited(status: Int32, message: String)
    /// The user pressed Stop.
    case cancelled
    /// Mole ran but printed something Disker cannot read, most likely a newer format.
    case unreadable(String)
    /// Mole declined, in its own words, e.g. an app that needs its maker's uninstaller.
    case declined(String)

    public var title: String {
        switch self {
        case .notInstalled: return "Mole isn't installed"
        case .launchFailed: return "Mole couldn't start"
        case .exited: return "Mole stopped with an error"
        case .cancelled: return "Stopped"
        case .unreadable: return "Disker couldn't read Mole's answer"
        case .declined: return "Mole won't do this"
        }
    }

    public var message: String {
        switch self {
        case .notInstalled:
            return "Clean Up uses Mole, a free command-line tool. Install it with Homebrew: brew install mole"
        case .launchFailed(let reason):
            return reason
        case .exited(let status, let message):
            let tail = message.trimmingCharacters(in: .whitespacesAndNewlines)
            return tail.isEmpty ? "Mole exited with status \(status)." : tail
        case .cancelled:
            return "Nothing more was changed after you pressed Stop."
        case .unreadable(let detail):
            return detail
        case .declined(let reason):
            return reason
        }
    }
}

/// Talks to the Mole CLI (https://github.com/tw93/mole).
///
/// Every call here runs Mole without a terminal, and every Mole command was checked for what
/// it does then (see `MoleOperation`). Previews and listings never change anything. Real runs
/// are started by the Clean Up model, only for the commands Mole itself allows unattended.
public struct MoleClient: Sendable {

    /// Versions whose output the parser has fixtures for.
    public static let testedVersions = ["1.43.1", "1.72.0"]

    private let binaryOverride: String?

    public init(binary: String? = nil) {
        self.binaryOverride = binary
    }

    // MARK: - Locating Mole

    private static let searchPaths = [
        "/opt/homebrew/bin/mole",  // Apple silicon Homebrew
        "/usr/local/bin/mole",  // Intel Homebrew
        "/opt/homebrew/bin/mo",
        "/usr/local/bin/mo",
    ]

    private static let cache = BinaryCache()

    /// Finds the Mole binary once and remembers it. Never starts a login shell: that took a
    /// noticeable moment on the main thread and is not needed when Homebrew's two prefixes
    /// and `PATH` cover every supported install.
    public func locateBinary() -> String? {
        if let binaryOverride { return binaryOverride }
        if let cached = Self.cache.value, FileManager.default.isExecutableFile(atPath: cached) {
            return cached
        }
        let pathDirectories = (ProcessInfo.processInfo.environment["PATH"] ?? "")
            .split(separator: ":").map { "\($0)/mole" }
        let found = (Self.searchPaths + pathDirectories).first {
            FileManager.default.isExecutableFile(atPath: $0)
        }
        Self.cache.value = found
        return found
    }

    /// Forgets the cached location, for "Check Again" after installing Mole.
    public static func forgetLocation() { cache.value = nil }

    /// What Mole runs with: Disker's environment plus Homebrew on `PATH` (a GUI app inherits a
    /// minimal one, and Mole calls `brew`), and a tall virtual terminal so list views that
    /// size themselves with `tput lines` print as many rows as they can.
    static func environment() -> [String: String] {
        var environment = ProcessInfo.processInfo.environment
        let path = environment["PATH"] ?? "/usr/bin:/bin:/usr/sbin:/sbin"
        environment["PATH"] = "/opt/homebrew/bin:/usr/local/bin:" + path
        environment["LINES"] = "60"
        environment["COLUMNS"] = "200"
        environment["HOME"] = NSHomeDirectory()
        return environment
    }

    /// A process for these arguments, not yet started.
    public func process(arguments: [String]) -> Result<MoleProcess, MoleFailure> {
        guard let binary = locateBinary() else { return .failure(.notInstalled) }
        return .success(
            MoleProcess(
                executable: binary, arguments: arguments, environment: Self.environment(),
                workingDirectory: NSHomeDirectory()))
    }

    /// Runs to completion and classifies the outcome.
    private func run(_ arguments: [String]) async -> Result<MoleProcess.Output, MoleFailure> {
        let process: MoleProcess
        switch self.process(arguments: arguments) {
        case .success(let made): process = made
        case .failure(let failure): return .failure(failure)
        }
        do {
            let output = try await process.run()
            if output.wasStopped { return .failure(.cancelled) }
            return .success(output)
        } catch is CancellationError {
            return .failure(.cancelled)
        } catch {
            return .failure(.launchFailed(error.localizedDescription))
        }
    }

    public func version() async -> String? {
        guard case .success(let output) = await run(["--version"]) else { return nil }
        for line in ANSIStripper.strip(output.stdout).split(separator: "\n") {
            if let range = line.range(of: "version ") {
                return String(line[range.upperBound...]).trimmingCharacters(in: .whitespaces)
            }
        }
        return nil
    }

    // MARK: - Previews

    /// Installers, found by Mole's rules without running Mole. Never changes anything.
    public func installerPreview(
        scanner: InstallerScanner = InstallerScanner()
    ) async -> Result<MolePreview, MoleFailure> {
        let found = await Task.detached(priority: .userInitiated) { scanner.scan() }.value
        let log = found.entries.isEmpty
            ? "No installer files found."
            : found.entries.map { "\($0.section)\t\($0.path)" }.joined(separator: "\n")
        return .success(
            MolePreview(
                operation: .installer, categories: [], paths: found.entries, summary: nil,
                notes: [], log: log, identities: found.identities))
    }

    /// A dry run of `configuration`. Never changes anything on disk.
    public func preview(_ configuration: MoleConfiguration) async -> Result<MolePreview, MoleFailure> {
        let operation = configuration.operation
        let startedAt = Date()
        let output: MoleProcess.Output
        switch await run(configuration.previewArguments()) {
        case .success(let result): output = result
        case .failure(let failure): return .failure(failure)
        }

        let log = ANSIStripper.plainText(output.stdout + (output.stderr.isEmpty ? "" : "\n" + output.stderr))

        // Uninstall's dry run ends with status 4 by design ("the list above is the plan"),
        // which is success here, not an error.
        let acceptable: Set<Int32> = operation == .uninstall ? [0, 4] : [0]
        guard case .exited(let status) = output.termination, acceptable.contains(status) else {
            let status: Int32
            if case .exited(let code) = output.termination { status = code } else { status = -1 }
            return .failure(.exited(status: status, message: Self.tail(of: ANSIStripper.plainText(output.stderr.isEmpty ? output.stdout : output.stderr))))
        }

        let text = ANSIStripper.plainText(output.stdout)
        switch operation {
        case .clean:
            let categories = MoleOutputParser.categories(in: text)
            // The per-path list is the stable half. Only a file written by *this* run counts;
            // an older one would describe a different moment.
            var paths: [MolePathEntry] = []
            let listURL = MoleCleanList.defaultURL
            if let manifest = try? String(contentsOf: listURL, encoding: .utf8) {
                let modified = (try? FileManager.default.attributesOfItem(atPath: listURL.path))?[
                    .modificationDate] as? Date
                if MoleCleanList.isCurrent(manifest, modified: modified, startedAt: startedAt) {
                    paths = MoleCleanList.parse(manifest)
                }
            }
            guard !categories.isEmpty || !paths.isEmpty else {
                return .failure(.unreadable(Self.formatHint))
            }
            return .success(
                MolePreview(
                    operation: operation, categories: categories, paths: paths,
                    summary: MoleOutputParser.summary(in: text),
                    notes: MoleOutputParser.notes(in: text), log: log))

        case .optimize:
            let categories = MoleOutputParser.categories(in: text)
            guard !categories.isEmpty else { return .failure(.unreadable(Self.formatHint)) }
            return .success(
                MolePreview(
                    operation: operation, categories: categories, paths: [], summary: nil,
                    notes: [], log: log))

        case .purge:
            let paths = MoleOutputParser.purgeCandidates(in: text)
            let summary = MoleOutputParser.summary(in: text)
            // "No artifacts found" is a real, empty answer; anything else unreadable is not.
            // Neither is a total with no folders under it: there would be nothing to review.
            if paths.isEmpty, (summary?.bytes ?? 0) > 0 || !Self.saysNothingFound(text) {
                return .failure(.unreadable(Self.formatHint))
            }
            return .success(
                MolePreview(
                    operation: operation, categories: [], paths: paths, summary: summary,
                    notes: [], log: log))

        case .installer:
            // Disker scans for installers itself (see `preview(_:)`'s caller); Mole's
            // installer command only draws an interactive selector.
            return .failure(.unreadable(Self.formatHint))

        case .uninstall:
            let paths = MoleOutputParser.uninstallPlan(in: text)
            // A plan with nothing Disker can recognise as being removed is not a plan.
            guard paths.contains(where: MolePreview.isUninstallRemoval) else {
                if let refusal = MoleOutputParser.uninstallRefusal(in: text) {
                    return .failure(.declined(refusal + ". Use the uninstaller that came with it."))
                }
                return .failure(.unreadable(Self.formatHint))
            }
            // Each path as it is now, so the run can tell if one was replaced meanwhile.
            let identities = FileIdentity.capture(
                paths.filter(MolePreview.isUninstallRemoval).map(\.path))
            return .success(
                MolePreview(
                    operation: operation, categories: [], paths: paths, summary: nil,
                    notes: [], log: log, identities: identities))
        }
    }

    /// The apps Mole can uninstall, with the exact name each one accepts.
    public func installedApps() async -> Result<[MoleApp], MoleFailure> {
        switch await run(["uninstall", "--list"]) {
        case .failure(let failure):
            return .failure(failure)
        case .success(let output):
            guard case .exited(0) = output.termination else {
                let status: Int32
                if case .exited(let code) = output.termination { status = code } else { status = -1 }
                return .failure(.exited(status: status, message: Self.tail(of: output.stderr)))
            }
            guard let apps = MoleApp.decodeList(output.stdout) else {
                return .failure(.unreadable(Self.formatHint))
            }
            return .success(apps)
        }
    }

    public func history(limit: Int = 20) async -> Result<MoleHistory, MoleFailure> {
        switch await run(["history", "--json", "--limit", String(limit)]) {
        case .failure(let failure):
            return .failure(failure)
        case .success(let output):
            guard let history = MoleHistory.decode(output.stdout) else {
                return .failure(.unreadable(Self.formatHint))
            }
            return .success(history)
        }
    }

    /// Kept for `diskerctl`: the clean preview as a summary report.
    public func dryRun() async throws -> MoleReport {
        switch await preview(MoleConfiguration(operation: .clean)) {
        case .success(let preview): return preview.report
        case .failure(let failure): return .unparseable(reason: failure.message)
        }
    }

    // MARK: - Helpers

    static let formatHint =
        "Its output wasn't in a format Disker recognises. Updating Mole usually fixes this; "
        + "Disker is tested with Mole \(testedVersions.joined(separator: " and "))."

    private static func saysNothingFound(_ text: String) -> Bool {
        let lowered = text.lowercased()
        return lowered.contains("no ") && (lowered.contains("found") || lowered.contains("nothing"))
    }

    /// The last few meaningful lines, which is where Mole explains a failure.
    public static func tail(of text: String, lines: Int = 4) -> String {
        text.split(separator: "\n")
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty && !$0.allSatisfy { $0 == "=" } }
            .suffix(lines)
            .joined(separator: "\n")
    }
}

private final class BinaryCache: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: String?

    var value: String? {
        get {
            lock.lock()
            defer { lock.unlock() }
            return stored
        }
        set {
            lock.lock()
            stored = newValue
            lock.unlock()
        }
    }
}

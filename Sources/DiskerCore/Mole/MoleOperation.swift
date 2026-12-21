import Foundation

/// The Mole commands Disker offers, and how each one is allowed to run.
///
/// Checked against Mole 1.72's scripts, not its help text. What decides the design is how each
/// command behaves when standard input is not a terminal:
///
/// - `clean` runs unattended. It skips the system-level steps (they need `sudo`) and says so.
/// - `purge` refuses unless given `--yes`, which confirms unattended cleanup.
/// - `uninstall` refuses to confirm without a terminal, on purpose: "a script or agent could
///   confirm an uninstall nobody reviewed".
/// - `installer` only offers an interactive selector.
/// - `optimize` asks for an administrator password for most of its tasks.
///
/// So every tool finishes inside Disker, each in the way that fits:
///
/// - Clean and Purge run Mole itself (Purge with `--yes`, after Disker's own confirmation).
/// - Installers: Disker finds the files by Mole's rules (`InstallerScanner`) and moves the
///   ones the user ticks to the Trash.
/// - Uninstall: Mole's dry run is the plan; Disker moves exactly those rows to the Trash
///   (`RemovalPlanner`), asking macOS for an administrator only for rows that need one.
/// - Optimize runs Mole without administrator rights, and Disker performs the few steps
///   Mole's preview said need them through macOS's own password prompt (`AdminScript`).
///
/// Disker never answers a Mole prompt and never collects a password.
public enum MoleOperation: String, CaseIterable, Identifiable, Sendable, Codable {
    case clean
    case purge
    case uninstall
    case installer
    case optimize

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .clean: return "Clean"
        case .purge: return "Project Files"
        case .uninstall: return "Uninstall Apps"
        case .installer: return "Installers"
        case .optimize: return "Optimize"
        }
    }

    public var summary: String {
        switch self {
        case .clean:
            return "Caches, logs, temporary files and leftovers from apps you already removed."
        case .purge:
            return "Build folders in your projects, such as node_modules, target and .venv."
        case .uninstall:
            return "Removes apps together with their support files and preferences."
        case .installer:
            return "Disk images, packages and archives of apps you already installed."
        case .optimize:
            return "Refreshes system caches and services, and repairs safe maintenance issues."
        }
    }

    public var symbolName: String {
        switch self {
        case .clean: return "sparkles"
        case .purge: return "hammer"
        case .uninstall: return "xmark.app"
        case .installer: return "shippingbox"
        case .optimize: return "gauge.with.dots.needle.67percent"
        }
    }

    /// Whether the run deletes files for good rather than moving them to the Trash.
    /// From Mole's README: "`clean`, `purge`, and `installer` delete permanently" — but
    /// Installers here are moved to the Trash by Disker, not deleted by Mole.
    public var deletesPermanently: Bool {
        self == .clean || self == .purge
    }

    /// Whether the run is Disker moving files to the Trash rather than Mole running.
    public var movesToTrash: Bool { self == .installer || self == .uninstall }

    /// Whether "Protect" means anything here. Clean and Purge both consult
    /// `~/.config/mole/whitelist` before removing a path.
    public var honoursWhitelist: Bool { self == .clean || self == .purge }

    /// The tag Mole writes in `operations.log` for a real run of this command.
    public var logTag: String { rawValue }
}

/// A configured Mole invocation.
public struct MoleConfiguration: Sendable, Equatable {
    public var operation: MoleOperation = .clean
    /// Purge only: list empty artifact folders too.
    public var includeEmpty = false
    /// Uninstall only. Each element is one name exactly as `mole uninstall --list` reported
    /// it, so "Parallels Desktop" stays one argument instead of becoming two.
    public var appNames: [String] = []

    public init(operation: MoleOperation = .clean) {
        self.operation = operation
    }

    /// Arguments for a preview, which never changes anything.
    public func previewArguments() -> [String] {
        var result = [operation.rawValue, "--dry-run"]
        if operation == .purge, includeEmpty { result.append("--include-empty") }
        if operation == .uninstall { result.append(contentsOf: appNames) }
        return result
    }

    /// Arguments for a real Mole run inside Disker. Nil for the tools Disker carries out
    /// itself (Installers and Uninstall move files to the Trash without running Mole).
    public func runArguments() -> [String]? {
        switch operation {
        case .clean:
            return ["clean"]
        case .purge:
            // `--yes` is Mole's own switch for confirming unattended cleanup. Disker passes it
            // only after its confirmation dialog, against a preview taken moments before.
            var result = ["purge", "--yes"]
            if includeEmpty { result.append("--include-empty") }
            return result
        case .optimize:
            // Without a terminal Mole skips the steps that need an administrator and says
            // so; Disker runs those itself, through macOS's password prompt.
            return ["optimize"]
        case .uninstall, .installer:
            return nil
        }
    }

    /// Arguments for Clean's optional Terminal run, the one way to include system caches:
    /// Mole asks for the administrator password there itself.
    public func terminalArguments() -> [String] {
        [operation.rawValue]
    }

    /// A shell command line, with every argument quoted so names with spaces survive.
    public func commandLine(binary: String = "mo", arguments: [String]) -> String {
        ([binary] + arguments).map(Self.shellQuoted).joined(separator: " ")
    }

    public static func shellQuoted(_ argument: String) -> String {
        let safe = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-_./=:@%+,"))
        if !argument.isEmpty, argument.unicodeScalars.allSatisfy(safe.contains) {
            return argument
        }
        return "'" + argument.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }
}

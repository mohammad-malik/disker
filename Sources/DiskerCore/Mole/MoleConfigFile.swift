import Foundation

/// One of Mole's plain-text lists: `~/.config/mole/whitelist` or `~/.config/mole/purge_paths`.
///
/// Both are one entry per line with `#` comments, which Mole reads itself on every run — so
/// editing them here is not writing behind Mole's back, it is the documented way to configure
/// it ("append paths below to ~/.config/mole/whitelist, one per line"). Comments and blank
/// lines are kept exactly where they were, and only entry lines are added or removed.
public struct MoleConfigFile: Sendable {

    public enum Kind: Sendable {
        /// Paths and patterns Clean and Purge must never remove.
        case whitelist
        /// Folders Purge searches for projects.
        case purgePaths

        var fileName: String {
            switch self {
            case .whitelist: return "whitelist"
            case .purgePaths: return "purge_paths"
            }
        }

        /// Written only when the file does not exist yet.
        ///
        /// For the whitelist this matters more than it looks. Mole's README: "An existing file
        /// replaces the optional defaults". Creating the file with nothing but the user's one
        /// new path would silently drop Mole's own default protections (Playwright browsers,
        /// Ollama models, Gradle caches…), so a new file starts with Mole 1.72's defaults.
        var seed: [String] {
            switch self {
            case .whitelist:
                return [
                    "# Mole Whitelist - Protected paths won't be deleted",
                    "# Created by Disker with Mole's default protections.",
                    "# Add one pattern per line to keep items safe.",
                    "",
                    "~/Library/Caches/ms-playwright*",
                    "~/Library/Caches/camoufox*",
                    "~/Library/Caches/Cypress*",
                    "~/.gradle/caches/*",
                    "~/.gradle/daemon/*",
                    "~/.ollama/models/*",
                    "~/Library/Caches/com.nssurge.surge-mac/*",
                    "~/Library/Application Support/com.nssurge.surge-mac/*",
                    "~/Library/Caches/org.R-project.R/R/renv/*",
                    "~/Library/Caches/JetBrains*",
                    "~/Library/Caches/com.jetbrains.toolbox*",
                    "~/Library/Caches/tealdeer/tldr-pages",
                    "~/Library/Application Support/JetBrains*",
                    "~/Library/Caches/com.apple.finder",
                    "~/Library/Mobile Documents*",
                    "FINDER_METADATA",
                ]
            case .purgePaths:
                return [
                    "# Mole Purge Paths - folders searched for project build artifacts",
                    "# Add one path per line (supports ~ for home directory)",
                    "",
                ]
            }
        }
    }

    public let kind: Kind
    public let url: URL

    public init(kind: Kind, directory: URL = MoleConfigFile.defaultDirectory) {
        self.kind = kind
        self.url = directory.appendingPathComponent(kind.fileName)
    }

    public static var defaultDirectory: URL {
        URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent(".config/mole")
    }

    public var exists: Bool { FileManager.default.fileExists(atPath: url.path) }

    /// The entries, in file order, without comments or blank lines.
    public func entries() -> [String] {
        Self.entries(in: lines())
    }

    static func entries(in lines: [String]) -> [String] {
        lines.map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty && !$0.hasPrefix("#") }
    }

    private func lines() -> [String] {
        guard let text = try? String(contentsOf: url, encoding: .utf8) else { return [] }
        var lines = text.components(separatedBy: "\n")
        if lines.last == "" { lines.removeLast() }
        return lines
    }

    /// Adds an entry unless an equivalent one is already there. Returns whether it changed.
    @discardableResult
    public func add(_ entry: String) throws -> Bool {
        let trimmed = entry.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty, !trimmed.hasPrefix("#") else { return false }
        var current = exists ? lines() : kind.seed
        let existing = Set(Self.entries(in: current).map { Self.normalized($0) })
        guard !existing.contains(Self.normalized(trimmed)) else { return false }
        current.append(trimmed)
        try write(current)
        return true
    }

    /// Removes every line equivalent to `entry`. Returns whether anything changed.
    @discardableResult
    public func remove(_ entry: String) throws -> Bool {
        guard exists else { return false }
        let target = Self.normalized(entry)
        let current = lines()
        let kept = current.filter { line in
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            return trimmed.isEmpty || trimmed.hasPrefix("#") || Self.normalized(trimmed) != target
        }
        guard kept.count != current.count else { return false }
        try write(kept)
        return true
    }

    /// Whether an entry protects `path` exactly or by one of the trailing globs Mole uses.
    public func contains(path: String) -> Bool {
        let target = Self.normalized(path)
        return entries().contains { entry in
            let pattern = Self.normalized(entry)
            if pattern == target { return true }
            return fnmatch(pattern, target, 0) == 0
        }
    }

    /// `~` and `$HOME` spelled out, so "~/Library/Caches/x" and "/Users/me/Library/Caches/x"
    /// are the same entry — which is how Mole compares them too.
    static func normalized(_ entry: String, home: String = NSHomeDirectory()) -> String {
        var value = entry.trimmingCharacters(in: .whitespaces)
        if value.hasPrefix("~/") || value == "~" { value = home + value.dropFirst() }
        if value.hasPrefix("$HOME") { value = home + value.dropFirst(5) }
        while value.count > 1, value.hasSuffix("/") { value.removeLast() }
        return value
    }

    private func write(_ lines: [String]) throws {
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try (lines.joined(separator: "\n") + "\n").write(to: url, atomically: true, encoding: .utf8)
    }
}

extension MoleConfigFile {
    /// Whether any of `entries` protects `path`, by exact match or by glob, the way Mole
    /// compares them. For checking many paths against one read of the file.
    public static func matches(path: String, entries: [String]) -> Bool {
        let target = normalized(path)
        return entries.contains { entry in
            let pattern = normalized(entry)
            return pattern == target || fnmatch(pattern, target, 0) == 0
                || target.hasPrefix(pattern + "/")
        }
    }
}

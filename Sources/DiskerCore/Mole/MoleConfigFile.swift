import CryptoKit
import Darwin
import Foundation

/// One of Mole's plain-text lists: `~/.config/mole/whitelist` or `~/.config/mole/purge_paths`.
///
/// Both are one entry per line with `#` comments, which Mole reads itself on every run — so
/// editing them here is not writing behind Mole's back, it is the documented way to configure
/// it ("append paths below to ~/.config/mole/whitelist, one per line"). Comments and blank
/// lines are kept exactly where they were, and only entry lines are added or removed.
///
/// A missing file and a file that cannot be read are different answers, and only the first
/// is "no entries". Mole 1.72 draws the same line (`mole_whitelist_file_state` in
/// `lib/core/base.sh`): it falls back to its defaults only for a confirmed `ENOENT`, and stops
/// rather than clean anything when the file is unreadable, a directory, or a broken link. So
/// every read here throws for those cases, and no edit ever writes over a file it could not
/// read: doing that would replace the user's protections with Disker's guess at them.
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

        var displayName: String {
            switch self {
            case .whitelist: return "protected locations"
            case .purgePaths: return "project folders"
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
                ] + MoleWhitelist.defaultEntries
            case .purgePaths:
                return [
                    "# Mole Purge Paths - folders searched for project build artifacts",
                    "# Add one path per line (supports ~ for home directory)",
                    "",
                ]
            }
        }
    }

    /// What a file held at one moment, used to tell whether it changed since.
    public enum Fingerprint: Sendable, Hashable {
        /// Confirmed absent, so Mole uses its defaults.
        case missing
        /// SHA-256 of the bytes, in hex. The same digest `shasum -a 256` prints.
        case contents(String)

        /// The token a Terminal handoff compares against before it runs Mole.
        public var token: String {
            switch self {
            case .missing: return "missing"
            case .contents(let digest): return digest
            }
        }
    }

    public enum FileError: Error, LocalizedError, Equatable, Sendable {
        /// Exists, or might, but cannot be read: permissions, an unreadable folder above it,
        /// an I/O error.
        case unreadable(path: String, reason: String)
        /// A directory, a broken symbolic link, or something else that is not a file.
        case notAFile(path: String)
        /// Not UTF-8, so Disker cannot edit it without mangling it.
        case undecodable(path: String)
        /// Something else wrote the file between Disker reading it and writing it back.
        case changedDuringEdit(path: String)
        /// An entry Mole would refuse, with Mole's reason.
        case invalidEntry(entry: String, reason: String)

        public var errorDescription: String? {
            switch self {
            case .unreadable(let path, let reason):
                return "Disker can't read \(path) (\(reason)). Mole won't clean while it can't read it either."
            case .notAFile(let path):
                return "\(path) isn't a readable file. It may be a folder or a broken link."
            case .undecodable(let path):
                return "\(path) isn't plain UTF-8 text, so Disker won't edit it. Fix it in a text editor."
            case .changedDuringEdit(let path):
                return "\(path) changed while Disker was editing it, so Disker left it alone. Try again."
            case .invalidEntry(let entry, let reason):
                return "Mole won't accept “\(entry)”: \(reason)."
            }
        }
    }

    /// One read of the file.
    public struct Contents: Sendable, Equatable {
        public let exists: Bool
        /// Every line, comments and blanks included, without line endings.
        public let lines: [String]
        public let fingerprint: Fingerprint

        /// The entries, in file order, without comments or blank lines.
        public var entries: [String] { MoleConfigFile.entries(in: lines) }
    }

    public let kind: Kind
    public let url: URL
    /// Runs between reading the file and writing it back. Tests use it to change the file
    /// underneath an edit.
    var beforeWrite: (@Sendable () -> Void)?

    public init(kind: Kind, directory: URL = MoleConfigFile.defaultDirectory) {
        self.kind = kind
        self.url = directory.appendingPathComponent(kind.fileName)
    }

    public static var defaultDirectory: URL {
        URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent(".config/mole")
    }

    // MARK: - Reading

    /// Reads the file, telling "not there" apart from "can't read it".
    public func read() throws -> Contents {
        guard let data = try readData() else {
            return Contents(exists: false, lines: [], fingerprint: .missing)
        }
        guard let text = String(data: data, encoding: .utf8) else {
            throw FileError.undecodable(path: url.path)
        }
        var lines = text.components(separatedBy: "\n")
        if lines.last == "" { lines.removeLast() }
        return Contents(exists: true, lines: lines, fingerprint: Self.fingerprint(of: data))
    }

    /// The entries, in file order. Throws rather than return an empty list for a file that
    /// is there but cannot be read.
    public func entries() throws -> [String] {
        try read().entries
    }

    /// What the file holds now, without decoding it.
    public func fingerprint() throws -> Fingerprint {
        guard let data = try readData() else { return .missing }
        return Self.fingerprint(of: data)
    }

    static func fingerprint(of data: Data) -> Fingerprint {
        .contents(SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined())
    }

    /// Nil only for a confirmed absence. Follows a symbolic link to a regular file, as Mole
    /// does, and refuses anything else.
    private func readData() throws -> Data? {
        let path = url.path
        var info = stat()
        if lstat(path, &info) != 0 {
            let code = errno
            if code == ENOENT { return nil }
            if code == ENOTDIR { throw FileError.notAFile(path: path) }
            throw FileError.unreadable(path: path, reason: String(cString: strerror(code)))
        }
        if (info.st_mode & S_IFMT) == S_IFLNK {
            if stat(path, &info) != 0 {
                let code = errno
                // A link to nothing is not "no file": Mole stops for it, and so does Disker.
                if code == ENOENT || code == ENOTDIR { throw FileError.notAFile(path: path) }
                throw FileError.unreadable(path: path, reason: String(cString: strerror(code)))
            }
        }
        guard (info.st_mode & S_IFMT) == S_IFREG else { throw FileError.notAFile(path: path) }

        let descriptor = open(path, O_RDONLY | O_CLOEXEC)
        guard descriptor >= 0 else {
            throw FileError.unreadable(path: path, reason: String(cString: strerror(errno)))
        }
        defer { close(descriptor) }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 16 * 1024)
        while true {
            let count = buffer.withUnsafeMutableBytes { Darwin.read(descriptor, $0.baseAddress, $0.count) }
            if count < 0, errno == EINTR { continue }
            if count < 0 {
                throw FileError.unreadable(path: path, reason: String(cString: strerror(errno)))
            }
            if count == 0 { break }
            data.append(contentsOf: buffer[0..<count])
        }
        return data
    }

    /// Mole trims `[[:space:]]` from both ends of a line, which includes a carriage return.
    static let moleSpace = CharacterSet(charactersIn: " \t\r\n\u{0B}\u{0C}")

    static func entries(in lines: [String]) -> [String] {
        lines.map { $0.trimmingCharacters(in: moleSpace) }
            .filter { !$0.isEmpty && !$0.hasPrefix("#") }
    }

    // MARK: - Editing

    /// Adds an entry unless an equivalent one is already there. Returns whether it changed.
    /// Throws, and leaves the file alone, for an entry Mole would refuse or a file that
    /// cannot be read.
    @discardableResult
    public func add(_ entry: String) throws -> Bool {
        let trimmed = entry.trimmingCharacters(in: Self.moleSpace)
        if let reason = Self.problem(with: trimmed, kind: kind) {
            throw FileError.invalidEntry(entry: trimmed, reason: reason)
        }
        let contents = try read()
        var current = contents.exists ? contents.lines : kind.seed
        let existing = Set(Self.entries(in: current).map { Self.normalized($0) })
        guard !existing.contains(Self.normalized(trimmed)) else { return false }
        current.append(trimmed)
        try write(current, expecting: contents.fingerprint)
        return true
    }

    /// Removes every line equivalent to `entry`. Returns whether anything changed.
    @discardableResult
    public func remove(_ entry: String) throws -> Bool {
        let contents = try read()
        guard contents.exists else { return false }
        let target = Self.normalized(entry)
        let kept = contents.lines.filter { line in
            let trimmed = line.trimmingCharacters(in: Self.moleSpace)
            return trimmed.isEmpty || trimmed.hasPrefix("#") || Self.normalized(trimmed) != target
        }
        guard kept.count != contents.lines.count else { return false }
        try write(kept, expecting: contents.fingerprint)
        return true
    }

    /// `~` and `$HOME` spelled out, so "~/Library/Caches/x" and "/Users/me/Library/Caches/x"
    /// are the same entry — which is how Mole compares them too.
    static func normalized(_ entry: String, home: String = NSHomeDirectory()) -> String {
        var value = MoleWhitelist.expand(entry.trimmingCharacters(in: moleSpace), home: home)
        while value.count > 1, value.hasSuffix("/") { value.removeLast() }
        return value
    }

    /// Writes only if the file still holds what the edit was based on, and writes through a
    /// symbolic link rather than replacing it, so a whitelist kept in a dotfiles repository
    /// stays linked.
    private func write(_ lines: [String], expecting: Fingerprint) throws {
        beforeWrite?()
        guard try fingerprint() == expecting else {
            throw FileError.changedDuringEdit(path: url.path)
        }
        let destination = url.resolvingSymlinksInPath()
        let permissions = (try? FileManager.default.attributesOfItem(atPath: destination.path))?[
            .posixPermissions]
        try FileManager.default.createDirectory(
            at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
        try (lines.joined(separator: "\n") + "\n").write(
            to: destination, atomically: true, encoding: .utf8)
        if let permissions {
            try? FileManager.default.setAttributes(
                [.posixPermissions: permissions], ofItemAtPath: destination.path)
        }
    }

    // MARK: - Validation

    /// Why Mole would refuse `entry`, or nil when it would accept it.
    ///
    /// The whitelist rules are Mole 1.72's own, from `load_mole_whitelist` in
    /// `lib/core/base.sh`, applied after the same `~` and `$HOME` expansion: no `..`, no
    /// control characters, absolute paths only, no `//`, and none of the system folders it
    /// refuses to protect. Mole drops such a line with a warning, so an entry Disker wrote
    /// would look protected here and protect nothing there.
    ///
    /// Project folders get the same treatment where it matters: Mole hands them to `find` as
    /// starting points, so a leading `-` would be read as an option.
    public static func problem(
        with rawEntry: String, kind: Kind, home: String = NSHomeDirectory()
    ) -> String? {
        let entry = rawEntry.trimmingCharacters(in: moleSpace)
        if entry.isEmpty { return "it's empty" }
        if entry.hasPrefix("#") { return "a line starting with # is a comment" }
        if entry.hasPrefix("-") { return "it can't start with a hyphen" }
        if entry.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) {
            return "it contains control characters"
        }
        switch kind {
        case .whitelist:
            if entry == MoleWhitelist.finderMetadataSentinel { return nil }
            let expanded = MoleWhitelist.expand(entry, home: home)
            if expanded.contains("..") { return "path traversal (..) isn't allowed" }
            if !expanded.hasPrefix("/") { return "it must be an absolute path or start with ~" }
            if expanded.contains("//") { return "it has consecutive slashes" }
            if MoleWhitelist.isRefusedSystemPath(expanded) { return "Mole won't protect system folders" }
            return nil
        case .purgePaths:
            let expanded = entry.hasPrefix("~") ? home + entry.dropFirst() : entry
            if !expanded.hasPrefix("/") { return "it must be an absolute path or start with ~" }
            if expanded.split(separator: "/").contains("..") { return "path traversal (..) isn't allowed" }
            if expanded.contains("//") { return "it has consecutive slashes" }
            return nil
        }
    }
}

/// Mole's whitelist as Mole applies it, for every place Disker says whether something is
/// protected: the Review table's status column, the bytes it subtracts, and the confirmation.
///
/// A port of `is_path_whitelisted` in Mole 1.72's `lib/core/app_protection.sh`. A path is
/// protected when it equals a pattern or matches it as a shell glob (where `*` crosses `/`,
/// as in bash's `[[ == ]]` and `fnmatch` without flags); when it is a parent of a protected
/// path, because Mole leaves the parent whole to keep the child; and when it sits inside a
/// protected folder named without wildcards.
public struct MoleWhitelist: Sendable, Equatable {

    /// Not a path: tells Mole to keep Finder's `.DS_Store` files.
    public static let finderMetadataSentinel = "FINDER_METADATA"

    /// Mole 1.72's `DEFAULT_WHITELIST_PATTERNS`, which apply only while there is no file.
    public static let defaultEntries = [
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
        finderMetadataSentinel,
    ]

    public struct Rejection: Sendable, Equatable {
        public let entry: String
        public let reason: String
    }

    /// Expanded and validated, in file order, without duplicates: Mole's `WHITELIST_PATTERNS`.
    public let patterns: [String]
    /// Lines Mole skips with a warning.
    public let rejected: [Rejection]

    /// `entries` from the file, or nil when there is no file and Mole's defaults apply.
    public init(entries: [String]?, home: String = NSHomeDirectory()) {
        var patterns: [String] = []
        var rejected: [Rejection] = []
        for entry in entries ?? Self.defaultEntries {
            if let reason = MoleConfigFile.problem(with: entry, kind: .whitelist, home: home) {
                rejected.append(Rejection(entry: entry, reason: reason))
                continue
            }
            let expanded = Self.expand(entry, home: home)
            if !patterns.contains(expanded) { patterns.append(expanded) }
        }
        self.patterns = patterns
        self.rejected = rejected
    }

    /// Mole's expansion: a leading `~`, then every `$HOME` and `${HOME}`.
    static func expand(_ entry: String, home: String) -> String {
        var value = entry
        if value.hasPrefix("~") { value = home + value.dropFirst() }
        value = value.replacingOccurrences(of: "${HOME}", with: home)
        value = value.replacingOccurrences(of: "$HOME", with: home)
        return value
    }

    static func isRefusedSystemPath(_ path: String) -> Bool {
        if path == "/" { return true }
        for root in ["/System", "/bin", "/sbin", "/usr/bin", "/usr/sbin", "/etc", "/var/db"] {
            if path == root || path.hasPrefix(root + "/") { return true }
        }
        return false
    }

    /// Mole's normalisation: one trailing slash off, and doubled slashes collapsed.
    private static func normalize(_ path: String) -> String {
        var value = path.hasSuffix("/") ? String(path.dropLast()) : path
        while value.contains("//") { value = value.replacingOccurrences(of: "//", with: "/") }
        return value
    }

    /// Whether Mole would leave `path` alone.
    public func protects(_ path: String) -> Bool {
        guard !path.isEmpty, !patterns.isEmpty else { return false }
        let target = Self.normalize(path)
        for pattern in patterns where pattern != Self.finderMetadataSentinel {
            let check = Self.normalize(pattern)
            let hasGlob = check.contains("*") || check.contains("?") || check.contains("[")
            if target == check || fnmatch(check, target, 0) == 0 { return true }
            // A parent of something protected is kept whole.
            if check.hasPrefix(target + "/") { return true }
            if !hasGlob, target.hasPrefix(check + "/") { return true }
        }
        return false
    }
}

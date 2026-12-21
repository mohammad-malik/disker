import Darwin
import Foundation

/// Decides what must never be suggested for deletion, and what deserves a second look.
///
/// Patterns are precompiled once in `init` into O(1) hash tables for:
/// 1. Literal absolute paths (and `/*` directory globs)
/// 2. Per-user `/Users/*/<literal>` rules (indexed by first component for fast rejection)
/// 3. Trailing-`*` prefix patterns (e.g. `~/Library/Caches/JetBrains*`), matching with
///    exact prefix comparison and O(1) ancestor lookup — zero `fnmatch` calls
/// 4. Arbitrary general globs (only these ever invoke `fnmatch`)
public struct SafetyPolicy: Sendable {

    private struct CompiledGlob: Sendable {
        let raw: String
        let base: String
        let baseWithSlash: String
        let trailingStarPrefix: String?
        let hasFixedRoot: Bool
        let baseParts: [String]
        let basePartHasGlob: [Bool]
        let firstLiteralComponent: String?

        init(pattern: String) {
            self.raw = pattern
            let base = pattern.hasSuffix("/*") ? String(pattern.dropLast(2)) : pattern
            self.base = base
            self.baseWithSlash = base + "/"
            self.trailingStarPrefix = pattern.hasSuffix("*") ? String(pattern.dropLast()) : nil
            self.hasFixedRoot = base.hasPrefix("/")
            let parts = base.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
            self.baseParts = parts
            self.basePartHasGlob = parts.map(SafetyPolicy.containsGlobCharacter)
            if hasFixedRoot, parts.count > 1, !SafetyPolicy.containsGlobCharacter(parts[1]) {
                self.firstLiteralComponent = parts[1]
            } else {
                self.firstLiteralComponent = nil
            }
        }
    }

    /// Literal absolute paths (and their `/*` bases) protected directly.
    private let literalProtectedPaths: Set<String>
    /// Strict ancestor directories of literal and trailing-`*` prefix patterns (O(1) lookup).
    private let literalProtectedAncestors: Set<String>

    /// Trailing-`*` literal prefixes (`<dir>/<namePrefix>*`), grouped by parent directory so
    /// unrelated directories do zero prefix comparisons.
    private let prefixGlobsByParentDir: [String: [String]]
    /// Flat list of trailing-`*` prefixes for standalone `isExcluded` calls on deep paths.
    private let trailingStarPrefixes: [String]

    /// Relative suffixes under `/Users/*/` (e.g. `".ssh"`, `"Library/Mobile Documents"`).
    private let perUserLiteralPaths: Set<String>
    /// First path components of `perUserLiteralPaths` (e.g. `".ssh"`, `"Library"`) for fast
    /// O(1) rejection of unrelated home subdirectories like `Documents` or `Projects`.
    private let perUserFirstComponents: Set<String>
    /// Strict ancestors of `perUserLiteralPaths` relative to `/Users/<account>/`.
    private let perUserLiteralAncestors: Set<String>

    /// Any remaining arbitrary wildcard patterns (rare; only these call `fnmatch`).
    private let globPatterns: [CompiledGlob]

    public init(protectedPatterns: [String] = [], home: String = NSHomeDirectory()) {
        let allPatterns =
            Self.protectedUserData.flatMap { pattern -> [String] in
                guard pattern.hasPrefix("~") else { return [pattern] }
                let relative = String(pattern.dropFirst())
                return [home + relative, "/Users/*" + relative]
            } + protectedPatterns

        var literalPaths = Set<String>()
        var literalAncestors = Set<String>()
        var byParentDir: [String: [String]] = [:]
        var starPrefixes: [String] = []
        var userPaths = Set<String>()
        var userFirstComps = Set<String>()
        var userAncestors = Set<String>()
        var globs: [CompiledGlob] = []

        for rawPattern in allPatterns {
            let base = rawPattern.hasSuffix("/*") ? String(rawPattern.dropLast(2)) : rawPattern
            let isLiteralBase = !Self.containsGlobCharacter(base)
            let isExactOrDirGlob = rawPattern == base || rawPattern == base + "/*"

            // Bucket 1: literal absolute path or `<literal>/*`
            if isExactOrDirGlob && isLiteralBase && base.hasPrefix("/") {
                literalPaths.insert(base)
                Self.insertStrictAncestors(of: base, into: &literalAncestors)
                continue
            }

            // Bucket 2: `/Users/*/<literal-relative>` (covers all built-in per-user rules)
            let perUserPrefix = "/Users/*/"
            if isExactOrDirGlob && base.hasPrefix(perUserPrefix) {
                let relative = String(base.dropFirst(perUserPrefix.count))
                if !relative.isEmpty && !Self.containsGlobCharacter(relative) {
                    userPaths.insert(relative)
                    let firstComp =
                        relative.firstIndex(of: "/").map { String(relative[..<$0]) } ?? relative
                    userFirstComps.insert(firstComp)
                    userAncestors.insert("")
                    var cursor = relative[...]
                    while let slash = cursor.lastIndex(of: "/") {
                        cursor = cursor[..<slash]
                        userAncestors.insert(String(cursor))
                    }
                    continue
                }
            }

            // Bucket 3: trailing-`*` literal prefix like `/Users/me/Library/Caches/JetBrains*`
            if rawPattern.hasSuffix("*"), rawPattern.hasPrefix("/") {
                let prefix = String(rawPattern.dropLast())
                if !prefix.isEmpty && !Self.containsGlobCharacter(prefix) {
                    starPrefixes.append(prefix)
                    if let slash = prefix.lastIndex(of: "/") {
                        let parentDir =
                            slash == prefix.startIndex ? "/" : String(prefix[..<slash])
                        let namePrefix = String(prefix[prefix.index(after: slash)...])
                        byParentDir[parentDir, default: []].append(namePrefix)
                        // The parent directory and all its strict ancestors contain protected content.
                        literalAncestors.insert(parentDir)
                        Self.insertStrictAncestors(of: parentDir, into: &literalAncestors)
                    }
                    continue
                }
            }

            // Bucket 4: arbitrary glob (e.g. `/Users/me/projects/*/node_modules/secrets`)
            globs.append(CompiledGlob(pattern: rawPattern))
        }

        self.literalProtectedPaths = literalPaths
        self.literalProtectedAncestors = literalAncestors
        self.prefixGlobsByParentDir = byParentDir
        self.trailingStarPrefixes = starPrefixes
        self.perUserLiteralPaths = userPaths
        self.perUserFirstComponents = userFirstComps
        self.perUserLiteralAncestors = userAncestors
        self.globPatterns = globs
    }

    private static func containsGlobCharacter(_ s: String) -> Bool {
        for byte in s.utf8 {
            if byte == UInt8(ascii: "*") || byte == UInt8(ascii: "?") || byte == UInt8(ascii: "[") {
                return true
            }
        }
        return false
    }

    private static func insertStrictAncestors(of path: String, into set: inout Set<String>) {
        var cursor = path[...]
        while let slash = cursor.lastIndex(of: "/") {
            if slash == cursor.startIndex {
                if path != "/" { set.insert("/") }
                break
            }
            cursor = cursor[..<slash]
            set.insert(String(cursor))
        }
    }

    /// Things that look exactly like caches and are not.
    private static let protectedUserData: [String] = [
        // Agent and editor history.
        "~/.codex/sessions",
        "~/.codex/history.jsonl",
        "~/.claude/projects",
        "~/.claude/history.jsonl",
        "~/Library/Application Support/Code/User/History",
        "~/Library/Application Support/Code - Insiders/User/History",
        "~/Library/Application Support/VSCodium/User/History",
        "~/Library/Application Support/Cursor/User/History",
        "~/Library/Application Support/Windsurf/User/History",
        "~/Library/Application Support/Antigravity/User/History",

        // Credentials, sitting inside or beside directories that are otherwise fair game.
        "~/.aws",
        "~/.ssh",
        "~/.gnupg",
        "~/.kube",
        "~/.npmrc",
        "~/.gradle/gradle.properties",
        "~/.m2/settings.xml",
        "~/.cargo/credentials.toml",
        "~/.docker/config.json",

        // Cloud sync roots.
        "~/Library/Mobile Documents",
        "~/Library/CloudStorage",
        "~/Dropbox",
        "~/Google Drive",
        "~/OneDrive",

        // Virtual machines.
        "~/Parallels",
        "~/Virtual Machines.localized",
    ]

    /// Package-manager global install roots, stored as raw UTF-8 byte arrays for fast byte
    /// scanning (avoids Swift's Unicode grapheme-cluster `String.contains` overhead).
    private static let globalInstallFragmentBytes: [[UInt8]] = [
        "/opt/homebrew/lib/node_modules",
        "/usr/local/lib/node_modules",
        "/opt/local/lib/node_modules",
        "/.bun/install/global",
        "/.npm-global",
        "/.yarn/global",
        "/.config/yarn/global",
        "/pnpm/global",
        "/.local/share/pnpm",
        "/.nvm/versions",
        "/.volta/tools",
        "/.asdf/installs",
        "/.rbenv/versions",
        "/.pyenv/versions",
        "/Cellar/",
        "/.cargo/bin",
        "/go/pkg/mod",
    ].map { Array($0.utf8) }

    /// Runtime caches an installed tool depends on.
    private static let toolRuntimeFragmentBytes: [[UInt8]] = [
        "/.cache/codex-runtimes",
        "/Application Support/Zed/node",
        "/Application Support/Code/User/globalStorage",
        "/.cache/ms-playwright",
        "/.cursor/extensions",
        "/.vscode/extensions",
    ].map { Array($0.utf8) }

    /// Package-manager and system volume prefixes. Everything inside is installed OS or
    /// managed software, never user build output — including Recovery/Preboot/VM volumes.
    private static let managedPrefixes: [(prefix: String, withSlash: String)] = [
        "/opt/homebrew",
        "/usr/local/Cellar",
        "/usr/local/Caskroom",
        "/opt/local",
        "/nix/store",
        "/System",
        "/Volumes/Recovery",
        "/Volumes/Preboot",
        "/Volumes/VM",
        "/Volumes/Update",
        "/Volumes/BaseSystem",
        "/Volumes/Hardware",
        "/Volumes/xarts",
        "/Volumes/iSCPreboot",
        "/Library/Developer/CommandLineTools",
        "/Library/Updates",
        "/private/var/db",
        "/private/var/vm",
    ].map { ($0, $0 + "/") }

    /// Loads the user's Mole whitelist so Disker honours the same protections.
    public static func loadingMoleWhitelist(
        home: String = NSHomeDirectory()
    ) -> SafetyPolicy {
        let path = home + "/.config/mole/whitelist"
        guard let contents = try? String(contentsOfFile: path, encoding: .utf8) else {
            return SafetyPolicy(home: home)
        }
        let patterns =
            contents
            .split(separator: "\n")
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty && !$0.hasPrefix("#") }
            .filter { $0 != "FINDER_METADATA" }
            .map { $0.hasPrefix("~") ? home + $0.dropFirst() : $0 }
        return SafetyPolicy(protectedPatterns: patterns, home: home)
    }

    static func normalized(_ path: String) -> String {
        ScanOptions.stripDataVolumePrefix(path)
    }

    /// Nothing at or below this path should be examined: it is managed software, a system
    /// volume, or the user asked for it to be left alone. Traversal stops here.
    public func isExcluded(_ rawPath: String) -> Bool {
        isExcludedNormalized(Self.normalized(rawPath), checkAncestors: true)
    }

    /// Fast path when caller already normalized `path`. During top-down tree traversal,
    /// `checkAncestors: false` skips walking up already-checked ancestors because traversal
    /// stops immediately at the first excluded directory.
    func isExcludedNormalized(_ path: String, checkAncestors: Bool = true) -> Bool {
        for entry in Self.managedPrefixes {
            if path == entry.prefix || path.hasPrefix(entry.withSlash) {
                return true
            }
        }
        if Self.containsAnyUTF8Fragment(path, fragments: Self.globalInstallFragmentBytes) {
            return true
        }
        if matchesLiteral(path, checkAncestors: checkAncestors) { return true }
        if matchesTrailingStarPrefix(path, checkAncestors: checkAncestors) { return true }
        if matchesPerUserLiteral(path, checkAncestors: checkAncestors) { return true }
        if !globPatterns.isEmpty {
            for glob in globPatterns {
                if matchesGlob(path: path, glob: glob) { return true }
            }
        }
        return false
    }

    /// This directory must not be offered for deletion, but its children are still worth
    /// examining.
    public func containsProtectedContent(_ rawPath: String) -> Bool {
        containsProtectedContentNormalized(Self.normalized(rawPath))
    }

    func containsProtectedContentNormalized(_ path: String) -> Bool {
        if literalProtectedAncestors.contains(path) { return true }

        if !perUserLiteralPaths.isEmpty {
            if path == "/" || path == "/Users" { return true }
            if path.hasPrefix("/Users/") {
                let afterUsers = path.dropFirst(7)
                if let slash = afterUsers.firstIndex(of: "/") {
                    let relative = afterUsers[afterUsers.index(after: slash)...]
                    let firstComp =
                        relative.firstIndex(of: "/").map { String(relative[..<$0]) }
                        ?? String(relative)
                    if perUserFirstComponents.contains(firstComp),
                        perUserLiteralAncestors.contains(String(relative))
                    {
                        return true
                    }
                } else if !afterUsers.isEmpty {
                    return true
                }
            }
        }

        if !globPatterns.isEmpty {
            var cachedPathParts: [String]?
            for glob in globPatterns {
                guard glob.hasFixedRoot else { continue }
                if glob.base.count > path.count && glob.base.hasPrefix(path) {
                    let next = glob.base.index(glob.base.startIndex, offsetBy: path.count)
                    if path == "/" || glob.base[next] == "/" { return true }
                }
                if let first = glob.firstLiteralComponent, path != "/" {
                    let prefix = "/" + first
                    if path != prefix && !path.hasPrefix(prefix + "/") { continue }
                }
                let pathParts: [String]
                if let existing = cachedPathParts {
                    pathParts = existing
                } else {
                    pathParts = path.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
                    cachedPathParts = pathParts
                }
                guard glob.baseParts.count > pathParts.count else { continue }
                var matched = true
                for i in 0..<pathParts.count {
                    if glob.basePartHasGlob[i] {
                        if fnmatch(glob.baseParts[i], pathParts[i], 0) != 0 {
                            matched = false
                            break
                        }
                    } else if glob.baseParts[i] != pathParts[i] {
                        matched = false
                        break
                    }
                }
                if matched { return true }
            }
        }
        return false
    }

    /// Whether `pattern` can only ever match something strictly inside `path`.
    static func pattern(_ pattern: String, canMatchSomethingInside path: String) -> Bool {
        if pattern.hasPrefix(path + "/") { return true }
        guard pattern.hasPrefix("/") else { return false }

        let patternParts = pattern.split(separator: "/", omittingEmptySubsequences: false)
        let pathParts = path.split(separator: "/", omittingEmptySubsequences: false)
        guard patternParts.count > pathParts.count else { return false }

        for (patternPart, pathPart) in zip(patternParts, pathParts) {
            guard fnmatch(String(patternPart), String(pathPart), 0) == 0 else { return false }
        }
        return true
    }

    /// True when removing this would break a working tool until it re-downloads.
    public func isToolRuntime(_ rawPath: String) -> Bool {
        isToolRuntimeNormalized(Self.normalized(rawPath))
    }

    func isToolRuntimeNormalized(_ path: String) -> Bool {
        Self.containsAnyUTF8Fragment(path, fragments: Self.toolRuntimeFragmentBytes)
    }

    /// Fast raw-byte substring scan using `memmem(3)`, avoiding Swift's Unicode
    /// grapheme-cluster comparison in `String.contains`.
    private static func containsAnyUTF8Fragment(_ path: String, fragments: [[UInt8]]) -> Bool {
        var copy = path
        return copy.withUTF8 { haystack in
            guard let hBase = haystack.baseAddress else { return false }
            let hLen = haystack.count
            for needle in fragments {
                let nLen = needle.count
                guard nLen <= hLen else { continue }
                let found = needle.withUnsafeBufferPointer { nBuf -> Bool in
                    guard let nBase = nBuf.baseAddress else { return false }
                    return memmem(hBase, hLen, nBase, nLen) != nil
                }
                if found { return true }
            }
            return false
        }
    }

    private func matchesLiteral(_ path: String, checkAncestors: Bool) -> Bool {
        if literalProtectedPaths.contains(path) { return true }
        guard checkAncestors, !literalProtectedPaths.isEmpty else { return false }
        var cursor = path[...]
        while let slash = cursor.lastIndex(of: "/"), slash > cursor.startIndex {
            cursor = cursor[..<slash]
            if literalProtectedPaths.contains(String(cursor)) { return true }
        }
        return false
    }

    private func matchesTrailingStarPrefix(_ path: String, checkAncestors: Bool) -> Bool {
        guard !trailingStarPrefixes.isEmpty else { return false }
        if !checkAncestors {
            // Fast path during top-down walk: only check prefixes whose parent matches `path`'s parent.
            guard let slash = path.lastIndex(of: "/") else { return false }
            let parentDir = slash == path.startIndex ? "/" : String(path[..<slash])
            guard let namePrefixes = prefixGlobsByParentDir[parentDir] else { return false }
            let leaf = path[path.index(after: slash)...]
            for prefix in namePrefixes {
                if leaf.hasPrefix(prefix) { return true }
            }
            return false
        }
        for prefix in trailingStarPrefixes {
            if path.hasPrefix(prefix) { return true }
        }
        return false
    }

    private func matchesPerUserLiteral(_ path: String, checkAncestors: Bool) -> Bool {
        guard !perUserLiteralPaths.isEmpty, path.hasPrefix("/Users/") else { return false }
        let afterUsers = path.dropFirst(7)
        guard let slash = afterUsers.firstIndex(of: "/") else { return false }
        let relative = afterUsers[afterUsers.index(after: slash)...]
        let firstComp =
            relative.firstIndex(of: "/").map { String(relative[..<$0]) } ?? String(relative)
        guard perUserFirstComponents.contains(firstComp) else { return false }
        if perUserLiteralPaths.contains(String(relative)) { return true }
        guard checkAncestors else { return false }
        var cursor = relative
        while let innerSlash = cursor.lastIndex(of: "/"), innerSlash > cursor.startIndex {
            cursor = cursor[..<innerSlash]
            if perUserLiteralPaths.contains(String(cursor)) { return true }
        }
        return false
    }

    private func matchesGlob(path: String, glob: CompiledGlob) -> Bool {
        if path == glob.base || path.hasPrefix(glob.baseWithSlash) { return true }
        if let prefix = glob.trailingStarPrefix, path.hasPrefix(prefix) { return true }
        if let first = glob.firstLiteralComponent {
            let prefix = "/" + first
            if path != prefix && !path.hasPrefix(prefix + "/") { return false }
        }
        return fnmatch(glob.raw, path, 0) == 0
    }
}

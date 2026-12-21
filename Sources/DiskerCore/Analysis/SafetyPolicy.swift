import Darwin
import Foundation

/// Decides what must never be suggested for deletion, and what deserves a second look.
///
/// The build-artifact rule matches on directory name, and that turned out to be far too
/// blunt. A real scan of this machine offered, under "Safe to remove":
///
///   * `/opt/homebrew/lib/node_modules` — every globally installed npm CLI, including the
///     user's own Claude Code install
///   * `~/.bun/install/global/node_modules` — the same thing for Bun
///
/// Those are not build output. They are installed programs, and removing them uninstalls
/// software rather than reclaiming space that rebuilds for free. A cleanup tool that
/// uninstalls your toolchain under a heading reading "Safe to remove" is worse than one that
/// finds nothing at all.
///
/// Patterns are precompiled once in `init` into provably equivalent O(1) fast paths,
/// preserving exact `fnmatch(pattern, path, 0)` (no `FNM_PATHNAME`, so `*` spans `/`) plus
/// directory-prefix semantics:
/// 1. Literal absolute paths (and `<literal>/*` directory globs)
/// 2. Per-user `/Users/*/<literal-relative>` rules, indexed by trailing leaf component so
///    `*` still spans path separators (protecting nested homes and nested cloud roots)
/// 3. Trailing-`*` literal prefix patterns (e.g. `~/Library/Caches/JetBrains*`)
/// 4. Arbitrary general globs, which fall back to `fnmatch(..., 0)` directly
public struct SafetyPolicy: Sendable {

    private struct CompiledGlob: Sendable {
        let raw: String
        let base: String
        let baseWithSlash: String
        let trailingStarPrefix: String?
        let hasFixedRoot: Bool
        let baseParts: [String]
        let basePartHasGlob: [Bool]
        /// Non-nil only when `raw` literally begins with `"/" + first + "/"` and `first`
        /// contains no glob characters (including `\`).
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
            if hasFixedRoot, parts.count > 2, !parts[1].isEmpty,
                !SafetyPolicy.containsGlobCharacter(parts[1])
            {
                self.firstLiteralComponent = parts[1]
            } else {
                self.firstLiteralComponent = nil
            }
        }
    }

    /// Literal absolute paths (and their `/*` bases) protected directly.
    private let literalProtectedPaths: Set<String>
    /// Strict non-root ancestor directories of literal and trailing-`*` prefix patterns.
    private let literalProtectedAncestors: Set<String>

    /// Trailing-`*` literal prefixes (`<dir>/<namePrefix>*`), grouped by parent directory so
    /// unrelated directories do zero prefix comparisons during top-down walks.
    private let prefixGlobsByParentDir: [String: [String]]
    /// Flat list of trailing-`*` prefixes for standalone `isExcluded` calls on deep paths.
    private let trailingStarPrefixes: [String]

    /// `/Users/*/<relative>` rules indexed by the last component of `<relative>`, mapping
    /// each leaf name to the `"/" + relative` suffixes that must match the tail of the
    /// path after `"/Users/"`. Because `*` spans `/` under `fnmatch(..., 0)`, checking
    /// `afterUsers.hasSuffix("/" + relative)` is mathematically equivalent to `fnmatch`
    /// while rejecting >99.9% of paths in one O(1) dictionary lookup on the leaf name.
    private let perUserSuffixesByLastComponent: [String: [String]]
    /// Exact `"/Users/*/" + relative` strings for the rare case of a literal `*` directory.
    private let perUserRawBases: [String]
    /// Strict non-empty ancestor paths relative to `/Users/<account>/` for
    /// `containsProtectedContent` (which uses component-wise `fnmatch`, matching `main`).
    private let perUserLiteralAncestors: Set<String>
    private let hasPerUserPatterns: Bool

    /// Any remaining arbitrary wildcard patterns (only these call `fnmatch`).
    private let globPatterns: [CompiledGlob]

    public init(protectedPatterns: [String] = [], home: String = NSHomeDirectory()) {
        // The built-ins come first and are never optional. A user's Mole whitelist is a
        // statement about their machine; this list is a statement about what a cleanup tool
        // must not touch on anybody's machine.
        //
        // "Anybody's" is meant literally, which is why each `~` entry expands twice. Disker
        // scans the whole data volume, so a machine with more than one account has other
        // people's `.ssh` and cloud roots in the tree, and binding the list to the running
        // user's home would have left every one of them offerable. The `/Users/*` form covers
        // the others; the supplied home covers the case where it does not live under /Users at
        // all. The wildcard is deliberately loose — it matches across path separators, so it
        // over-protects a directory of the same name nested deeper, which is the direction to
        // err in.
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
        var userSuffixesByLeaf: [String: [String]] = [:]
        var userRawBases: [String] = []
        var userAncestors = Set<String>()
        var globs: [CompiledGlob] = []

        for rawPattern in allPatterns {
            let base = rawPattern.hasSuffix("/*") ? String(rawPattern.dropLast(2)) : rawPattern
            let isLiteralBase = !Self.containsGlobCharacter(base)
            let isExactOrDirGlob = rawPattern == base || rawPattern == base + "/*"

            // Bucket 1: literal absolute path or `<literal>/*` (excluding `/` and trailing `/`).
            if isExactOrDirGlob && isLiteralBase && base.hasPrefix("/") && base != "/"
                && !base.hasSuffix("/")
            {
                literalPaths.insert(base)
                Self.insertStrictAncestors(of: base, into: &literalAncestors)
                continue
            }

            // Bucket 2: exact `/Users/*/<literal-relative>` (no trailing `/*`).
            // Covers all built-in per-user rules while preserving `*` spanning `/`.
            let perUserPrefix = "/Users/*/"
            if rawPattern.hasPrefix(perUserPrefix) && !rawPattern.hasSuffix("/*") {
                let relative = String(rawPattern.dropFirst(perUserPrefix.count))
                if !relative.isEmpty && !relative.hasPrefix("/") && !relative.hasSuffix("/")
                    && !Self.containsGlobCharacter(relative)
                {
                    let leaf =
                        relative.lastIndex(of: "/").map {
                            String(relative[relative.index(after: $0)...])
                        } ?? relative
                    let slashSuffix = "/" + relative
                    if userSuffixesByLeaf[leaf]?.contains(slashSuffix) != true {
                        userSuffixesByLeaf[leaf, default: []].append(slashSuffix)
                    }
                    userRawBases.append(rawPattern)
                    var cursor = relative[...]
                    while let slash = cursor.lastIndex(of: "/") {
                        cursor = cursor[..<slash]
                        if !cursor.isEmpty {
                            userAncestors.insert(String(cursor))
                        }
                    }
                    continue
                }
            }

            // Bucket 3: trailing-`*` literal prefix like `/Users/me/Library/Caches/JetBrains*`
            // (not ending in `/*`, which Bucket 1 or Bucket 4 handles).
            if rawPattern.hasSuffix("*"), !rawPattern.hasSuffix("/*"), rawPattern.hasPrefix("/") {
                let prefix = String(rawPattern.dropLast())
                if !prefix.isEmpty && !prefix.hasSuffix("/") && !Self.containsGlobCharacter(prefix) {
                    starPrefixes.append(prefix)
                    if let slash = prefix.lastIndex(of: "/") {
                        let parentDir =
                            slash == prefix.startIndex ? "/" : String(prefix[..<slash])
                        let namePrefix = String(prefix[prefix.index(after: slash)...])
                        byParentDir[parentDir, default: []].append(namePrefix)
                        if parentDir != "/" {
                            literalAncestors.insert(parentDir)
                            Self.insertStrictAncestors(of: parentDir, into: &literalAncestors)
                        }
                    }
                    continue
                }
            }

            // Bucket 4: arbitrary glob (e.g. `/Users/me/projects/*/node_modules/secrets` or
            // patterns with `?`, `[...]`, `\`, or `/Users/*/foo/*`).
            globs.append(CompiledGlob(pattern: rawPattern))
        }

        self.literalProtectedPaths = literalPaths
        self.literalProtectedAncestors = literalAncestors
        self.prefixGlobsByParentDir = byParentDir
        self.trailingStarPrefixes = starPrefixes
        self.perUserSuffixesByLastComponent = userSuffixesByLeaf
        self.perUserRawBases = userRawBases
        self.perUserLiteralAncestors = userAncestors
        self.hasPerUserPatterns = !userRawBases.isEmpty
        self.globPatterns = globs
    }

    private static func containsGlobCharacter(_ s: String) -> Bool {
        for byte in s.utf8 {
            if byte == UInt8(ascii: "*") || byte == UInt8(ascii: "?")
                || byte == UInt8(ascii: "[") || byte == UInt8(ascii: "\\")
            {
                return true
            }
        }
        return false
    }

    /// Inserts every strict non-root ancestor directory of `path` (e.g. for `/a/b/c`, inserts
    /// `/a/b` and `/a`, matching `pattern(_:canMatchSomethingInside:)`).
    private static func insertStrictAncestors(of path: String, into set: inout Set<String>) {
        var cursor = path[...]
        while let slash = cursor.lastIndex(of: "/") {
            if slash == cursor.startIndex {
                break
            }
            cursor = cursor[..<slash]
            set.insert(String(cursor))
        }
    }

    /// Things that look exactly like caches and are not.
    ///
    /// Every entry here was proposed as a deletion candidate by somebody, or sits one
    /// directory away from something that was. The failure this defends against is not a rule
    /// author writing a bad exclusion — it is a rule author six months from now who has never
    /// heard of `~/.codex/sessions`, sees a 1.1 GB directory inside a dotfile cache root, and
    /// writes the obvious rule. Per-rule exclusions only ever defend against the dangers the
    /// rule's author already imagined.
    private static let protectedUserData: [String] = [
        // Agent and editor history. Dot-directories full of large files, none of it cache:
        // 1.1 GB of session transcripts and 555 MB of project history on the machine this
        // list was written on.
        "~/.codex/sessions",
        "~/.codex/history.jsonl",
        "~/.claude/projects",
        "~/.claude/history.jsonl",
        // The editor's own record of edits that were never committed. For anyone who has
        // ever recovered work from it, this is the only copy.
        //
        // Spelled out per editor rather than as `*/User/History`. A pattern that starts with a
        // wildcard can be matched against a path, but it says nothing about *ancestors*: there
        // is no way to ask "could this pattern match something inside here" when the pattern
        // has no fixed root, so the ancestor check below could never protect the directories
        // above it. Absolute patterns keep that check meaningful.
        "~/Library/Application Support/Code/User/History",
        "~/Library/Application Support/Code - Insiders/User/History",
        "~/Library/Application Support/VSCodium/User/History",
        "~/Library/Application Support/Cursor/User/History",
        "~/Library/Application Support/Windsurf/User/History",
        "~/Library/Application Support/Antigravity/User/History",

        // Credentials, sitting inside or beside directories that are otherwise fair game.
        // `~/.gradle/gradle.properties` is the sharpest: the caches next to it are a rule we
        // actively want, and the signing keys are one directory over.
        "~/.aws",
        "~/.ssh",
        "~/.gnupg",
        "~/.kube",
        "~/.npmrc",
        "~/.gradle/gradle.properties",
        "~/.m2/settings.xml",
        "~/.cargo/credentials.toml",
        "~/.docker/config.json",

        // Cloud sync roots. A file inside one of these is not a local copy of something —
        // it *is* the thing, and deleting it propagates the delete to every other device the
        // user owns. The safe operation, evicting the local copy while keeping the remote,
        // exists only in each provider's own API. A filesystem tool must not attempt it.
        "~/Library/Mobile Documents",
        "~/Library/CloudStorage",
        "~/Dropbox",
        "~/Google Drive",
        "~/OneDrive",

        // A virtual machine is closer to a Documents folder than to a cache. Offering to
        // delete one is offering to delete a computer.
        "~/Parallels",
        "~/Virtual Machines.localized",
    ]

    /// Package-manager global install roots, stored as raw UTF-8 byte arrays for fast byte
    /// scanning (avoids Swift's Unicode grapheme-cluster `String.contains` overhead).
    ///
    /// Deleting any of these removes installed executables. Matched as path fragments so the
    /// rule holds for Intel (`/usr/local`) and Apple silicon (`/opt/homebrew`) alike.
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
        "/Cellar/",           // Homebrew's own store
        "/.cargo/bin",
        "/go/pkg/mod",        // module cache; re-downloading is expensive and offline-hostile
    ].map { Array($0.utf8) }

    /// Runtime caches an installed tool depends on.
    ///
    /// These do regenerate, so they are not protected outright — but removing one breaks the
    /// tool until it can re-download, which is not what "safe" should mean. They are demoted
    /// to the review tier instead of being offered as free wins.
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
    ///
    /// If someone has told Mole to leave `~/.gradle/caches` alone, Disker offering to delete
    /// it is the app arguing with a decision the user already made.
    public static func loadingMoleWhitelist(
        home: String = NSHomeDirectory()
    ) -> SafetyPolicy {
        let path = home + "/.config/mole/whitelist"
        guard let contents = try? String(contentsOfFile: path, encoding: .utf8) else {
            // `home` has to be forwarded even here. Without it the built-in protections expand
            // against the *process* user's home rather than the requested one, so scanning
            // another account leaves its transcripts, credentials and cloud roots unguarded.
            return SafetyPolicy(home: home)
        }
        let patterns =
            contents
            .split(separator: "\n")
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty && !$0.hasPrefix("#") }
            // A bare sentinel, not a path.
            .filter { $0 != "FINDER_METADATA" }
            .map { $0.hasPrefix("~") ? home + $0.dropFirst() : $0 }
        return SafetyPolicy(protectedPatterns: patterns, home: home)
    }

    /// Scanning the data volume yields paths beginning `/System/Volumes/Data`, while every
    /// whitelist entry and every user-facing path is written as `/Users/…`. Without folding
    /// the two together, no whitelist pattern ever matched during a real scan — the
    /// protections silently did nothing.
    static func normalized(_ path: String) -> String {
        ScanOptions.stripDataVolumePrefix(path)
    }

    /// Nothing at or below this path should be examined: it is managed software, a system
    /// volume, or the user asked for it to be left alone. Traversal stops here.
    public func isExcluded(_ rawPath: String) -> Bool {
        isExcludedNormalized(Self.normalized(rawPath), checkAncestors: true)
    }

    /// True if `path` or any of its ancestor directories is excluded. Used once at the root
    /// of `RecommendationEngine.analyze` so scans rooted beneath a protected directory (such
    /// as `/Users/a/backups/Dropbox/p`) stop immediately even though `walk` begins at the
    /// root's children.
    func isExcludedOrHasExcludedAncestor(_ normalizedPath: String) -> Bool {
        if isExcludedNormalized(normalizedPath, checkAncestors: true) { return true }
        var cursor = normalizedPath[...]
        while let slash = cursor.lastIndex(of: "/"), slash > cursor.startIndex {
            cursor = cursor[..<slash]
            if isExcludedNormalized(String(cursor), checkAncestors: true) { return true }
        }
        return false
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
        if matchesPerUserSuffix(path) { return true }
        if !globPatterns.isEmpty {
            for glob in globPatterns {
                if matchesGlob(path: path, glob: glob) { return true }
            }
        }
        return false
    }

    /// This directory must not be offered for deletion, but its children are still worth
    /// examining.
    ///
    /// Distinct from `isExcluded` on purpose. The whitelist protects `~/.gradle/caches`, so
    /// offering `~/.gradle` wholesale would destroy the protected contents — but treating the
    /// same rule as a traversal stop made every ancestor protected too, and pruned the entire
    /// home directory along with it. Refusing to *offer* is not a reason to stop *looking*.
    public func containsProtectedContent(_ rawPath: String) -> Bool {
        containsProtectedContentNormalized(Self.normalized(rawPath))
    }

    func containsProtectedContentNormalized(_ path: String) -> Bool {
        if path.isEmpty {
            if !literalProtectedPaths.isEmpty || hasPerUserPatterns || !trailingStarPrefixes.isEmpty {
                return true
            }
        }
        if literalProtectedAncestors.contains(path) { return true }

        if hasPerUserPatterns {
            if path == "/Users" { return true }
            if path.hasPrefix("/Users/") {
                let afterUsers = path.dropFirst(7)
                if let slash = afterUsers.firstIndex(of: "/") {
                    let relative = afterUsers[afterUsers.index(after: slash)...]
                    if !relative.isEmpty, perUserLiteralAncestors.contains(String(relative)) {
                        return true
                    }
                } else {
                    return true
                }
            }
        }

        if !globPatterns.isEmpty {
            var cachedPathParts: [String]?
            for glob in globPatterns {
                guard glob.hasFixedRoot else { continue }
                if glob.base.hasPrefix(path + "/") { return true }
                guard path.hasPrefix("/") else { continue }
                if let first = glob.firstLiteralComponent {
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
    ///
    /// Comparing the pattern's text against the path directly is enough while patterns are
    /// literal, and wrong the moment one holds a wildcard: a Mole entry like
    /// `~/projects/*/node_modules/secrets` never looks like a descendant of
    /// `~/projects/app/node_modules` as text, so the directory above it could be offered whole
    /// and take the protected content with it. Components are compared pairwise instead, each
    /// with its own glob match, and the pattern has to run deeper than the path to be inside it.
    static func pattern(_ pattern: String, canMatchSomethingInside path: String) -> Bool {
        if pattern.hasPrefix(path + "/") { return true }
        // A pattern with no fixed root describes a shape, not a location, so nothing can be
        // concluded about what sits above it.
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

    /// Provably equivalent to `fnmatch("/Users/*/<relative>", path, 0) == 0` plus the
    /// literal directory-prefix rule (`path == base || path.hasPrefix(base + "/")`).
    private func matchesPerUserSuffix(_ path: String) -> Bool {
        guard hasPerUserPatterns, path.hasPrefix("/Users/") else { return false }
        let afterUsers = path.dropFirst(7)
        if let lastSlash = afterUsers.lastIndex(of: "/") {
            let leaf = String(afterUsers[afterUsers.index(after: lastSlash)...])
            if let suffixes = perUserSuffixesByLastComponent[leaf] {
                for suffix in suffixes {
                    if afterUsers.hasSuffix(suffix) { return true }
                }
            }
        }
        // Only a path with a literal `*` component can match `path == base || hasPrefix(base + "/")`
        // without already matching `fnmatch`.
        if path.hasPrefix("/Users/*/") {
            for base in perUserRawBases {
                if path == base || path.hasPrefix(base + "/") { return true }
            }
        }
        return false
    }

    private func matchesGlob(path: String, glob: CompiledGlob) -> Bool {
        if path == glob.base || path.hasPrefix(glob.baseWithSlash) { return true }
        if let prefix = glob.trailingStarPrefix, path.hasPrefix(prefix) { return true }
        if let first = glob.firstLiteralComponent {
            if !path.hasPrefix("/" + first + "/") { return false }
        }
        return fnmatch(glob.raw, path, 0) == 0
    }
}

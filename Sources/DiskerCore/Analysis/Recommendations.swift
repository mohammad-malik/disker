import Darwin
import Foundation
import os

public struct Recommendation: Sendable, Identifiable {
    /// Deterministic ID derived from family + normalized path so SwiftUI rows preserve
    /// identity across re-analysis passes.
    public let id: UUID
    public let title: String
    public let detail: String
    public let path: String
    public let size: UInt64
    public let tier: Tier
    public let symbolName: String
    /// What acting on this suggestion actually does.
    public let action: Action
    /// What kind of thing this is, which is what lets several of them collapse into one row.
    public let family: Family

    /// Location with `/System/Volumes/Data` normalized away and the home directory
    /// abbreviated to `~`.
    public let displayPath: String

    private static let processHome = NSHomeDirectory()

    init(
        title: String, detail: String, path: String, size: UInt64,
        tier: Tier, symbolName: String, family: Family, action: Action = .moveToTrash,
        home: String = Recommendation.processHome
    ) {
        self.id = Self.stableID(familyKey: family.key, path: path)
        self.family = family
        self.title = title
        self.detail = detail
        self.path = path
        self.size = size
        self.tier = tier
        self.symbolName = symbolName
        self.action = action
        self.displayPath = Self.makeDisplayPath(for: path, home: home)
    }

    /// Normalizes `/System/Volumes/Data` before abbreviating `home` to `~`.
    static func makeDisplayPath(for path: String, home: String = processHome) -> String {
        let normalized = SafetyPolicy.normalized(path)
        let parent = (normalized as NSString).deletingLastPathComponent
        if parent == home {
            return "~"
        }
        if parent.hasPrefix(home),
            let next = parent.index(
                parent.startIndex, offsetBy: home.count, limitedBy: parent.endIndex),
            next < parent.endIndex,
            parent[next] == "/"
        {
            return "~" + parent[next...]
        }
        return parent
    }

    /// Deterministic 128-bit UUID derived from `(familyKey, normalizedPath)`.
    private static func stableID(familyKey: String, path: String) -> UUID {
        let key = "\(familyKey)\0\(SafetyPolicy.normalized(path))"
        var h1: UInt64 = 0xcbf29ce484222325
        var h2: UInt64 = 0x84222325cbf29ce4
        for byte in key.utf8 {
            h1 ^= UInt64(byte)
            h1 &*= 0x100000001b3
            h2 ^= UInt64(byte) &+ 0x9e3779b97f4a7c15
            h2 = (h2 << 13) | (h2 >> 51)
            h2 &*= 0xbf58476d1ce4e5b9
        }
        var bytes = (
            UInt8(truncatingIfNeeded: h1 >> 56),
            UInt8(truncatingIfNeeded: h1 >> 48),
            UInt8(truncatingIfNeeded: h1 >> 40),
            UInt8(truncatingIfNeeded: h1 >> 32),
            UInt8(truncatingIfNeeded: h1 >> 24),
            UInt8(truncatingIfNeeded: h1 >> 16),
            (UInt8(truncatingIfNeeded: h1 >> 8) & 0x0f) | 0x50,
            UInt8(truncatingIfNeeded: h1),
            (UInt8(truncatingIfNeeded: h2 >> 56) & 0x3f) | 0x80,
            UInt8(truncatingIfNeeded: h2 >> 48),
            UInt8(truncatingIfNeeded: h2 >> 40),
            UInt8(truncatingIfNeeded: h2 >> 32),
            UInt8(truncatingIfNeeded: h2 >> 24),
            UInt8(truncatingIfNeeded: h2 >> 16),
            UInt8(truncatingIfNeeded: h2 >> 8),
            UInt8(truncatingIfNeeded: h2)
        )
        return withUnsafePointer(to: &bytes) { ptr in
            UUID(uuid: ptr.pointee)
        }
    }

    /// Returns a copy at a different tier, used when a match is real but riskier than the
    /// rule that found it assumed.
    func reclassified(as tier: Tier, detail: String) -> Recommendation {
        Recommendation(
            title: title, detail: detail, path: path, size: size,
            tier: tier, symbolName: symbolName, family: family, action: action)
    }

    public struct Family: Hashable, Sendable {
        public let key: String
        public let plural: String
        public let scope: String
        public let phrasing: Phrasing

        public init(key: String, plural: String, scope: String, phrasing: Phrasing = .scattered) {
            self.key = key
            self.plural = plural
            self.scope = scope
            self.phrasing = phrasing
        }

        public enum Phrasing: Sendable, Hashable {
            /// "node_modules across 14 projects"
            case scattered
            /// "3 large files you have not opened"
            case counted
        }

        public func groupTitle(count: Int) -> String {
            switch phrasing {
            case .scattered: return "\(plural) across \(count) \(scope)"
            case .counted: return "\(count) \(plural)"
            }
        }

        public static let trash = Family(key: "trash", plural: "Trash", scope: "accounts")
        public static let staleDownloads = Family(
            key: "stale-downloads", plural: "downloads you have not opened in months",
            scope: "files", phrasing: .counted)
        public static let staleFiles = Family(
            key: "stale-files", plural: "large files you have not opened in months",
            scope: "files", phrasing: .counted)

        public static func directory(named name: String) -> Family {
            if let known = knownDirectories[name] { return known }
            return Family(key: name, plural: name, scope: "places")
        }

        private static let knownDirectories: [String: Family] = {
            let venv = Family(
                key: "virtualenv", plural: "Python virtual environments", scope: "projects")
            let entries: [(String, Family)] = [
                ("node_modules", Family(key: "node_modules", plural: "node_modules", scope: "projects")),
                (".venv", venv),
                ("venv", venv),
                (".next", Family(key: ".next", plural: "Next.js build output", scope: "projects")),
                (".nuxt", Family(key: ".nuxt", plural: "Nuxt build output", scope: "projects")),
                (".build", Family(key: ".build", plural: "Swift build folders", scope: "projects")),
                ("target", Family(key: "target", plural: "Rust and Maven build folders", scope: "projects")),
                ("Pods", Family(key: "Pods", plural: "CocoaPods folders", scope: "projects")),
                ("DerivedData", Family(key: "DerivedData", plural: "DerivedData folders", scope: "places")),
                ("__pycache__", Family(key: "__pycache__", plural: "Python bytecode caches", scope: "places")),
                (".pytest_cache", Family(key: ".pytest_cache", plural: "pytest caches", scope: "places")),
                (".mypy_cache", Family(key: ".mypy_cache", plural: "mypy caches", scope: "places")),
                (".tox", Family(key: ".tox", plural: "tox environments", scope: "places")),
                (".gradle", Family(key: ".gradle", plural: "Gradle caches", scope: "places")),
            ]
            return Dictionary(uniqueKeysWithValues: entries)
        }()
    }

    public enum Action: Sendable {
        case moveToTrash
        case emptyTrash
    }

    public enum Tier: Int, Sendable, Comparable {
        case safe = 0
        case review = 1
        case informational = 2

        public static func < (lhs: Tier, rhs: Tier) -> Bool { lhs.rawValue < rhs.rawValue }

        public var label: String {
            switch self {
            case .safe: return "Safe to remove"
            case .review: return "Review first"
            case .informational: return "Worth knowing"
            }
        }
    }
}

public struct RecommendationGroup: Sendable, Identifiable {
    public let tier: Recommendation.Tier
    public let items: [Recommendation]
    public let entries: [RecommendationEntry]
    public let totalSize: UInt64

    public var id: Int { tier.rawValue }

    public init(tier: Recommendation.Tier, items: [Recommendation]) {
        self.tier = tier
        self.items = items
        self.totalSize = items.reduce(UInt64(0)) { $0 &+ $1.size }
        self.entries = Self.entries(for: items, tier: tier)
    }

    public static let clusterThreshold = 3

    private static func entries(
        for items: [Recommendation], tier: Recommendation.Tier
    ) -> [RecommendationEntry] {
        var byFamily: [Recommendation.Family: [Recommendation]] = [:]
        var order: [Recommendation.Family] = []
        for item in items {
            if byFamily[item.family] == nil { order.append(item.family) }
            byFamily[item.family, default: []].append(item)
        }

        var entries: [RecommendationEntry] = []
        for family in order {
            let members = byFamily[family] ?? []
            let clusterable = members.allSatisfy { $0.action == .moveToTrash }
            guard members.count >= clusterThreshold, clusterable else {
                entries.append(contentsOf: members.map { .single($0) })
                continue
            }
            entries.append(
                .cluster(
                    RecommendationCluster(
                        tier: tier, family: family,
                        items: members.sorted { $0.size > $1.size })))
        }
        return entries.sorted { $0.size > $1.size }
    }

    public static func group(_ recommendations: [Recommendation]) -> [RecommendationGroup] {
        var buckets: [Recommendation.Tier: [Recommendation]] = [:]
        for item in recommendations {
            buckets[item.tier, default: []].append(item)
        }
        return buckets.keys.sorted().map { RecommendationGroup(tier: $0, items: buckets[$0] ?? []) }
    }
}

public enum RecommendationEntry: Sendable, Identifiable {
    case single(Recommendation)
    case cluster(RecommendationCluster)

    public var id: String {
        switch self {
        case .single(let item): return item.id.uuidString
        case .cluster(let cluster): return cluster.id
        }
    }

    public var size: UInt64 {
        switch self {
        case .single(let item): return item.size
        case .cluster(let cluster): return cluster.totalSize
        }
    }
}

public struct RecommendationCluster: Sendable, Identifiable {
    public let tier: Recommendation.Tier
    public let family: Recommendation.Family
    public let items: [Recommendation]
    public let totalSize: UInt64

    public var id: String { "\(tier.rawValue):\(family.key)" }
    public var title: String { family.groupTitle(count: items.count) }
    public var detail: String { items.first?.detail ?? "" }
    public var symbolName: String { items.first?.symbolName ?? "folder.fill" }
    public var largest: Recommendation? { items.first }

    public var largestLabel: String? {
        guard let largest else { return nil }
        switch family.phrasing {
        case .scattered: return (largest.displayPath as NSString).lastPathComponent
        case .counted: return largest.title
        }
    }

    public init(
        tier: Recommendation.Tier, family: Recommendation.Family, items: [Recommendation]
    ) {
        self.tier = tier
        self.family = family
        self.items = items
        self.totalSize = items.reduce(UInt64(0)) { $0 &+ $1.size }
    }
}

public enum RecommendationEngine {

    private static let perfLog = Logger(subsystem: "dev.disker.Disker", category: "Performance")
    private static let signposter = OSSignposter(logger: perfLog)

    /// Minimum size for cache / build-artifact directory suggestions. Keeps hundreds of
    /// tiny 4 KB `__pycache__` and `.pytest_cache` directories out of the list.
    public static let minimumDirectoryRecommendationSize: UInt64 = 1_000_000  // 1 MB

    /// Build artefacts and caches that any competent toolchain will recreate.
    ///
    /// Matched on exact directory name, and never descended into — the interesting unit is
    /// "this node_modules is 400 MB", not the twelve thousand files inside it.
    private static let regenerableDirectories: Set<String> = [
        "node_modules", "DerivedData", ".build", "__pycache__", ".venv", "venv",
        ".gradle", ".next", ".nuxt", "Pods", ".tox", ".pytest_cache", ".mypy_cache",
        "target",  // Rust and Maven
    ]

    /// Direct children of `Library/Developer/Xcode` that Xcode rebuilds or re-downloads on
    /// demand.
    ///
    /// Strict allowlist on purpose: `Archives` holds signed release builds and dSYMs you
    /// cannot recreate, and `UserData` holds custom key bindings, themes, code snippets and
    /// breakpoints. Never match unknown children under `Library/Developer/Xcode`.
    private static let regenerableXcodeDirectories: Set<String> = [
        "DerivedData",
        "iOS DeviceSupport",
        "watchOS DeviceSupport",
        "tvOS DeviceSupport",
        "visionOS DeviceSupport",
        "Products",
        "Caches",
    ]

    /// Rules requiring sibling or interior project markers before a generic directory name
    /// can be suggested. Prevents matching unrelated folders named `target`, `Pods`, `venv`, etc.
    private struct MarkerRule {
        let parentExact: Set<String>
        let parentSuffixes: [String]
        let childExact: Set<String>
    }

    private static let markerRules: [String: MarkerRule] = [
        "target": MarkerRule(
            parentExact: ["Cargo.toml", "pom.xml", "build.sbt", "build.gradle", "build.gradle.kts", "mvnw"],
            parentSuffixes: [],
            childExact: []
        ),
        "Pods": MarkerRule(
            parentExact: ["Podfile", "Podfile.lock"],
            parentSuffixes: [".xcodeproj", ".xcworkspace", ".podspec"],
            childExact: []
        ),
        "venv": MarkerRule(
            parentExact: [
                "pyproject.toml", "requirements.txt", "setup.py", "setup.cfg",
                "Pipfile", "poetry.lock", "uv.lock", "environment.yml",
            ],
            parentSuffixes: [],
            childExact: ["pyvenv.cfg"]
        ),
        ".venv": MarkerRule(
            parentExact: [
                "pyproject.toml", "requirements.txt", "setup.py", "setup.cfg",
                "Pipfile", "poetry.lock", "uv.lock", "environment.yml",
            ],
            parentSuffixes: [],
            childExact: ["pyvenv.cfg"]
        ),
        ".build": MarkerRule(
            parentExact: ["Package.swift", "Package.resolved", "Makefile", "CMakeLists.txt"],
            parentSuffixes: [".xcodeproj"],
            childExact: ["workspace-state.json", "debug", "release", "checkouts"]
        ),
        ".next": MarkerRule(
            parentExact: ["package.json", "next.config.js", "next.config.mjs", "next.config.ts"],
            parentSuffixes: [],
            childExact: ["BUILD_ID", "cache", "server", "static"]
        ),
        ".nuxt": MarkerRule(
            parentExact: ["package.json", "nuxt.config.ts", "nuxt.config.js"],
            parentSuffixes: [],
            childExact: ["tsconfig.json", "dist"]
        ),
        ".tox": MarkerRule(
            parentExact: ["tox.ini", "pyproject.toml", "setup.cfg"],
            parentSuffixes: [],
            childExact: []
        ),
    ]

    /// Caches/environments that regenerate but are ambiguous or disruptive enough to belong
    /// in "Review first" rather than "Safe to remove".
    private static let reviewOnlyDirectories: Set<String> = [
        ".venv", "venv", ".tox", ".gradle",
    ]

    /// Directory suffixes that mark a macOS bundle.
    ///
    /// Recommendations never descend into these. Electron and similar frameworks ship a real
    /// `node_modules` inside `Contents/Resources`, and it matched the build-artifact rule
    /// exactly — so the list offered to delete the internals of installed applications, which
    /// would break them. Nothing inside a bundle is a build artifact from the user's point of
    /// view; it is part of the shipped program.
    private static let bundleExtensions: Set<String> = [
        "app", "framework", "bundle", "appex", "xpc", "plugin", "kext",
        "prefPane", "qlgenerator", "component", "systemextension", "dext",
        "mdimporter", "saver", "service", "wdgt", "photoslibrary", "musiclibrary",
        "tvlibrary", "fcpbundle", "logicx", "band", "sparsebundle",
    ]

    static func isBundle(_ name: String) -> Bool {
        // Fast reject: ~95% of directory names contain no dot at all.
        guard let dot = name.utf8.lastIndex(of: UInt8(ascii: ".")), dot != name.utf8.startIndex else {
            return false
        }
        let extStart = name.utf8.index(after: dot)
        guard extStart < name.utf8.endIndex else { return false }
        let ext = String(name[extStart...])
        return bundleExtensions.contains(ext)
    }

    private static let largeFileThreshold: UInt64 = 1_000_000_000  // 1 GB
    private static let staleInterval: TimeInterval = 180 * 24 * 3600  // ~6 months
    private static let downloadStaleInterval: TimeInterval = 90 * 24 * 3600

    public static func analyze(
        result: ScanResult,
        now: Date = Date(),
        policy: SafetyPolicy = SafetyPolicy.loadingMoleWhitelist()
    ) -> [Recommendation] {
        let started = ContinuousClock.now
        let signpostID = signposter.makeSignpostID()
        let signpostState = signposter.beginInterval("RecommendationAnalyze", id: signpostID)
        var found: [Recommendation] = []
        defer {
            signposter.endInterval("RecommendationAnalyze", signpostState)
            let elapsed = ContinuousClock.now - started
            let ms = Int(elapsed.components.seconds) * 1000
                + Int(elapsed.components.attoseconds / 1_000_000_000_000_000)
            perfLog.info("RecommendationAnalyze complete count=\(found.count) duration_ms=\(ms)")
        }

        let rawRoot = result.rootPath == "/" ? "" : result.rootPath
        let normalizedRootBase = SafetyPolicy.normalized(result.rootPath)
        let normRoot = normalizedRootBase == "/" ? "" : normalizedRootBase

        // If the scan root itself (or any ancestor of it) is already excluded, nothing beneath
        // it may be recommended — checking once up front keeps top-down `checkAncestors: false`
        // sound even when `result.rootPath` is not `/`.
        if !normRoot.isEmpty, policy.isExcludedOrHasExcludedAncestor(normRoot) {
            return []
        }

        /// The only way onto `found`.
        ///
        /// Every rule routes through here, so the protections hold for rules nobody has
        /// written yet. Before this existed the file branch appended straight to the array
        /// and consulted no policy at all: a large stale file inside a directory that merely
        /// *contains* protected content was offered, and files under an excluded directory
        /// were spared only because traversal happened to stop above them. Protection by
        /// accident is not protection.
        func emit(_ recommendation: Recommendation) {
            let normPath = SafetyPolicy.normalized(recommendation.path)
            guard !policy.isExcludedNormalized(normPath),
                !policy.containsProtectedContentNormalized(normPath)
            else { return }
            found.append(recommendation)
        }

        // Reusable path component stack avoids allocating a new `[String]` per directory.
        var components: [String] = []
        components.reserveCapacity(32)

        func walk(
            _ node: FileNode,
            parent: FileNode,
            parentPath: String,
            path: String,
            normalizedPath: String
        ) {
            if node.isDirectory {
                // Stop at bundle boundaries. Everything below belongs to an installed
                // application, not to the user's projects, and removing any of it breaks
                // the app rather than reclaiming build output.
                //
                // `bundleRules` is the single exception, and it is the only code in the app
                // that ever sees inside a bundle. The `return` below it is load-bearing: the
                // walk never recurses past this point, so `classifyDirectory`, the sibling
                // hook, the stale-file rule and every rule written after this one remain
                // structurally unable to reach a bundle's interior. Adding a rule cannot open
                // that door by accident — it has to be typed into the switch inside
                // `bundleRules`, which a test pins.
                if isBundle(node.name) {
                    bundleRules(node, path: path).forEach(emit)
                    return
                }

                // Installed software, system volumes, and anything the user told Mole to
                // protect. Descending is pointless too — nothing beneath a global install
                // root is build output. Top-down walk stops at the first excluded directory,
                // so ancestors have already been checked (`checkAncestors: false`).
                if policy.isExcludedNormalized(normalizedPath, checkAncestors: false) { return }

                // Xcode's irreplaceable folders (Archives with signed builds and dSYMs,
                // UserData with snippets and key bindings) and any child not on the
                // regenerable allowlist are closed as whole subtrees. Declining to offer the
                // folder itself is not enough: the stale-file and generic rules would still
                // reach a large .xcarchive payload inside it.
                let depth = components.count
                if depth >= 4,
                    components[depth - 4] == "Library",
                    components[depth - 3] == "Developer",
                    components[depth - 2] == "Xcode",
                    !regenerableXcodeDirectories.contains(components[depth - 1])
                {
                    return
                }

                // Holds something protected, so it cannot be offered as a whole — but keep
                // walking, since unprotected artifacts may still sit inside it.
                if policy.containsProtectedContentNormalized(normalizedPath) {
                    for child in node.children {
                        let childPath = path + "/" + child.name
                        let childNorm = normalizedPath + "/" + child.name
                        components.append(child.name)
                        walk(
                            child, parent: node, parentPath: path,
                            path: childPath, normalizedPath: childNorm)
                        components.removeLast()
                    }
                    return
                }

                // Rules that read a whole set of siblings and keep some of them. Runs before
                // the single-node rules because it decides which children are still worth
                // visiting: `claimed` names the ones it has spoken for, and the walk skips
                // exactly those rather than stopping, since Arc's snapshots sit in a directory
                // full of things the walker still has to see.
                let siblings = classifySiblingSets(
                    in: node, components: components, path: path, now: now)
                if !siblings.matches.isEmpty {
                    siblings.matches.forEach(emit)
                }
                if !siblings.claimed.isEmpty {
                    for child in node.children where !siblings.claimed.contains(child.name) {
                        let childPath = path + "/" + child.name
                        let childNorm = normalizedPath + "/" + child.name
                        components.append(child.name)
                        walk(
                            child, parent: node, parentPath: path,
                            path: childPath, normalizedPath: childNorm)
                        components.removeLast()
                    }
                    return
                }

                if var match = classifyDirectory(
                    node, parent: parent, parentPath: parentPath,
                    components: components, path: path, now: now)
                {
                    // Regenerable, but removing it breaks a working tool until it can
                    // re-download. That is not what "safe" should promise.
                    if policy.isToolRuntimeNormalized(normalizedPath), match.tier == .safe {
                        match = match.reclassified(
                            as: .review,
                            detail: "Cache for an installed tool — it will re-download this, "
                                + "but the tool stops working until it does.")
                    }
                    emit(match)
                    // Do not descend: the directory is the actionable unit, and its contents
                    // would otherwise generate hundreds of redundant suggestions.
                    return
                }

                for child in node.children {
                    let childPath = path + "/" + child.name
                    let childNorm = normalizedPath + "/" + child.name
                    components.append(child.name)
                    walk(
                        child, parent: node, parentPath: path,
                        path: childPath, normalizedPath: childNorm)
                    components.removeLast()
                }
            } else if node.size >= largeFileThreshold,
                let match = classifyFile(node, path: path, components: components, now: now)
            {
                emit(match)
            }
        }

        let rootParentPath = result.rootPath
        for child in result.root.children {
            let childPath = rawRoot + "/" + child.name
            let childNorm = normRoot + "/" + child.name
            components.append(child.name)
            walk(
                child, parent: result.root, parentPath: rootParentPath,
                path: childPath, normalizedPath: childNorm)
            components.removeLast()
        }

        // Largest first within each tier, so the most valuable action is always on top.
        return found.sorted {
            $0.tier == $1.tier ? $0.size > $1.size : $0.tier < $1.tier
        }
    }

    /// The only rules permitted inside a bundle.
    ///
    /// Two editing applications keep enormous regenerable caches inside their document
    /// packages, and refusing to look makes Disker useless to the users with the worst disk
    /// problems: a Final Cut library's render files run to hundreds of gigabytes. The risk is
    /// equally plain, because one directory over sits `Original Media`, which for a library
    /// imported with copy is frequently the only copy of the footage that exists.
    ///
    /// So this matches exact names at a fixed depth and never recurses. There is no name list
    /// shared with the generic rules, no fall-through, and no traversal: the only way for
    /// anything else inside a bundle to be suggested is for somebody to type its name here.
    ///
    /// Both are `review` rather than `safe`. Regenerating them costs no data, which reads like
    /// the definition of safe, but re-rendering a large library takes hours or days, and the
    /// engine already demotes regenerable-but-disruptive elsewhere for exactly that reason.
    /// Trashing files inside a library the app currently has open can also corrupt it, which
    /// the detail says out loud since Disker cannot tell whether the app is running.
    static func bundleRules(_ node: FileNode, path: String) -> [Recommendation] {
        guard let dot = node.name.utf8.lastIndex(of: UInt8(ascii: ".")) else { return [] }
        let ext = node.name[node.name.utf8.index(after: dot)...]
        switch ext {
        case "fcpbundle":
            return node.children.flatMap { event in
                event.children.filter {
                    $0.name == "Render Files" || $0.name == "Analysis Files"
                }
                .filter { $0.size > 0 }
                .map { generated in
                    Recommendation(
                        title: "\(generated.name) in \(event.name)",
                        detail: "Final Cut re-creates these on demand. Quit Final Cut first: "
                            + "changing a library it has open can corrupt it.",
                        path: path + "/" + event.name + "/" + generated.name,
                        size: generated.size, tier: .review, symbolName: "film.stack",
                        family: Recommendation.Family(
                            key: "fcp-generated-media", plural: "Final Cut render files",
                            scope: "events"))
                }
            }
        case "logicx":
            return node.children.filter { $0.name == "Freeze Files" && $0.size > 0 }
                .map { freeze in
                    Recommendation(
                        title: "Freeze files in \(node.name)",
                        detail: "Rendered frozen tracks. Logic rebuilds them only if the "
                            + "plugins that made them are still installed.",
                        path: path + "/" + freeze.name, size: freeze.size, tier: .review,
                        symbolName: "snowflake",
                        family: Recommendation.Family(
                            key: "logic-freeze-files", plural: "Logic freeze files",
                            scope: "projects"))
                }
        default:
            return []
        }
    }

    /// Rules that compare a directory's children against each other.
    static func classifySiblingSets(
        in node: FileNode, components: [String], path: String, now: Date
    ) -> (matches: [Recommendation], claimed: Set<String>) {
        guard !node.children.isEmpty else { return ([], []) }

        if let match = chromiumExtensionVersions(in: node, components: components, path: path) {
            return match
        }
        if let match = gradleVersionCaches(in: node, components: components, path: path) {
            return match
        }
        if let match = androidBuildToolVersions(in: node, components: components, path: path) {
            return match
        }
        if let match = appVersionDirectories(in: node, components: components, path: path) {
            return match
        }
        if let match = arcSidebarSnapshots(in: node, components: components, path: path) {
            return match
        }
        if let match = gameEngineProject(in: node, path: path) {
            return match
        }
        return ([], [])
    }

    private static func chromiumExtensionVersions(
        in node: FileNode, components: [String], path: String
    ) -> (matches: [Recommendation], claimed: Set<String>)? {
        let count = components.count
        guard count >= 4,
            components[count - 4] == "User Data",
            components[count - 2] == "Extensions",
            let stale = VersionOrder.superseded(among: node.children.map(\.name))
        else { return nil }

        let staleNames = Set(stale)
        let matches = node.children.filter { staleNames.contains($0.name) && $0.size > 0 }
            .map { child in
                Recommendation(
                    title: "\(node.name) \(child.name)",
                    detail: "An older copy of a browser extension. Only the newest version is "
                        + "ever loaded, and that one stays.",
                    path: path + "/" + child.name, size: child.size, tier: .safe,
                    symbolName: "puzzlepiece.extension.fill",
                    family: Recommendation.Family(
                        key: "chromium-extension-versions",
                        plural: "old browser extension versions", scope: "places"))
            }
        return matches.isEmpty ? nil : (matches, Set(node.children.map(\.name)))
    }

    private static func gradleVersionCaches(
        in node: FileNode, components: [String], path: String
    ) -> (matches: [Recommendation], claimed: Set<String>)? {
        guard node.name == "caches",
            components.count >= 2,
            components[components.count - 2] == ".gradle"
        else { return nil }

        let versions = node.children.filter { VersionOrder.parse($0.name) != nil }
        guard versions.count >= 2 else { return nil }

        guard let newest = versions.compactMap(\.accessTime).max() else { return nil }
        let stale = versions.filter { child in
            guard let accessed = child.accessTime else { return false }
            return accessed < newest
        }
        guard !stale.isEmpty else { return nil }

        let matches = stale.map { child in
            Recommendation(
                title: "Gradle \(child.name)",
                detail: "A cache for a Gradle version you have stopped building with. The next "
                    + "build that needs it re-downloads its dependencies.",
                path: path + "/" + child.name, size: child.size, tier: .safe,
                symbolName: "shippingbox.fill",
                family: Recommendation.Family(
                    key: "gradle-version-caches", plural: "Gradle version caches",
                    scope: "versions"))
        }
        return (matches, Set(versions.map(\.name)))
    }

    private static func androidBuildToolVersions(
        in node: FileNode, components: [String], path: String
    ) -> (matches: [Recommendation], claimed: Set<String>)? {
        let isPlatforms = node.name == "platforms"
        guard node.name == "build-tools" || isPlatforms,
            components.count >= 2,
            components[components.count - 2] == "sdk" || components[components.count - 2] == "Sdk"
        else { return nil }

        let prefix = "android-"
        let versions: [String: String] = node.children.reduce(into: [:]) { table, child in
            let version =
                isPlatforms
                ? (child.name.hasPrefix(prefix) ? String(child.name.dropFirst(prefix.count)) : child.name)
                : child.name
            table[child.name] = version
        }

        guard let stale = VersionOrder.superseded(among: Array(versions.values)) else {
            return nil
        }
        let staleVersions = Set(stale)
        let matches = node.children.filter { child in
            guard let version = versions[child.name] else { return false }
            return staleVersions.contains(version) && child.size > 0
        }
        .map { child in
            Recommendation(
                title: "Android \(node.name) \(child.name)",
                detail: "An older Android SDK component. The SDK manager re-downloads it "
                    + "if a project pins that version.",
                path: path + "/" + child.name, size: child.size, tier: .review,
                symbolName: "hammer.fill",
                family: Recommendation.Family(
                    key: "android-sdk-versions", plural: "old Android SDK versions",
                    scope: "versions"))
        }
        return matches.isEmpty ? nil : (matches, Set(node.children.map(\.name)))
    }

    private static let selfUpdatingAppDirectories: Set<String> = [
        "discord", "discordcanary", "discordptb", "discorddevelopment",
    ]

    private static func appVersionDirectories(
        in node: FileNode, components: [String], path: String
    ) -> (matches: [Recommendation], claimed: Set<String>)? {
        guard components.count >= 2,
            components[components.count - 2] == "Application Support",
            node.children.count >= 2,
            selfUpdatingAppDirectories.contains(node.name.lowercased()),
            let stale = VersionOrder.superseded(among: node.children.map(\.name))
        else { return nil }

        let staleNames = Set(stale)
        let matches = node.children.filter { staleNames.contains($0.name) && $0.size > 0 }
            .map { child in
                Recommendation(
                    title: "\(node.name) \(child.name)",
                    detail: "An older build of \(node.name). The app launches the newest one, "
                        + "which stays where it is.",
                    path: path + "/" + child.name, size: child.size, tier: .safe,
                    symbolName: "app.badge.fill",
                    family: Recommendation.Family(
                        key: "stale-app-versions", plural: "old app versions", scope: "apps"))
            }
        return matches.isEmpty ? nil : (matches, Set(node.children.map(\.name)))
    }

    private static func arcSidebarSnapshots(
        in node: FileNode, components: [String], path: String
    ) -> (matches: [Recommendation], claimed: Set<String>)? {
        guard node.name == "Arc",
            components.count >= 2,
            components[components.count - 2] == "Application Support"
        else { return nil }

        let snapshots = node.children.filter {
            $0.name.hasPrefix("StorableSidebar.") && $0.name.hasSuffix(".json")
                && $0.name != "StorableSidebar.json"
        }
        let stale = snapshots.sorted { $0.name > $1.name }.dropFirst(3)
        guard stale.count >= 2 else { return nil }

        let matches = stale.map { child in
            Recommendation(
                title: child.name,
                detail: "A snapshot of your Arc sidebar. Arc writes a new one on every change "
                    + "and reads none of them; the live sidebar and the three newest stay.",
                path: path + "/" + child.name, size: child.size, tier: .safe,
                symbolName: "clock.arrow.circlepath",
                family: Recommendation.Family(
                    key: "arc-sidebar-snapshots", plural: "old Arc sidebar snapshots",
                    scope: "files", phrasing: .counted))
        }
        return (matches, Set(snapshots.map(\.name)))
    }

    /// Single-pass, zero-allocation check for Unity (`Assets` + `ProjectSettings` + `Library`)
    /// and Unreal (`*.uproject` + `DerivedDataCache` / `Intermediate`) projects.
    private static func gameEngineProject(
        in node: FileNode, path: String
    ) -> (matches: [Recommendation], claimed: Set<String>)? {
        guard node.children.count >= 2 else { return nil }

        var hasAssets = false
        var hasProjectSettings = false
        var unityLibrary: FileNode?
        var hasUproject = false
        var unrealDDC: FileNode?
        var unrealIntermediate: FileNode?

        for child in node.children {
            let name = child.name
            if child.isDirectory {
                if name == "Assets" {
                    hasAssets = true
                } else if name == "ProjectSettings" {
                    hasProjectSettings = true
                } else if name == "Library" {
                    unityLibrary = child
                } else if name == "DerivedDataCache" {
                    unrealDDC = child
                } else if name == "Intermediate" {
                    unrealIntermediate = child
                }
            } else if !hasUproject && name.count > 9 && name.hasSuffix(".uproject") {
                hasUproject = true
            }
        }

        if hasAssets && hasProjectSettings, let library = unityLibrary, library.size > 0 {
            let match = Recommendation(
                title: "Unity Library in \(node.name)",
                detail: "Unity re-imports this from Assets when the project opens. Close the "
                    + "project first.",
                path: path + "/Library", size: library.size, tier: .safe,
                symbolName: "cube.transparent.fill",
                family: Recommendation.Family(
                    key: "unity-library", plural: "Unity import caches", scope: "projects"))
            return ([match], ["Library"])
        }

        if hasUproject {
            var matches: [Recommendation] = []
            var claimed: Set<String> = []
            for candidate in [unrealDDC, unrealIntermediate] {
                guard let child = candidate, child.size > 0 else { continue }
                matches.append(
                    Recommendation(
                        title: "\(child.name) in \(node.name)",
                        detail: "Compiled shaders and build intermediates Unreal re-derives when the "
                            + "project opens. The first open afterwards is slow.",
                        path: path + "/" + child.name, size: child.size, tier: .safe,
                        symbolName: "cube.fill",
                        family: Recommendation.Family(
                            key: "unreal-derived-data", plural: "Unreal derived data caches",
                            scope: "projects"))
                )
                claimed.insert(child.name)
            }
            if !matches.isEmpty { return (matches, claimed) }
        }

        return nil
    }

    /// Checks whether a directory (or its parent) carries a project marker, consulting the
    /// in-memory children first and falling back to `access(2)` only when small files were
    /// folded into an `.aggregate` child during a real scan.
    private static func hasMarker(
        in directory: FileNode,
        directoryPath: String,
        exactNames: Set<String>,
        suffixes: [String] = []
    ) -> Bool {
        guard !exactNames.isEmpty || !suffixes.isEmpty else { return false }
        var hasAggregate = false
        for child in directory.children {
            if child.kind == .aggregate {
                hasAggregate = true
                continue
            }
            if exactNames.contains(child.name) { return true }
            if !suffixes.isEmpty {
                for suffix in suffixes where child.name.hasSuffix(suffix) {
                    return true
                }
            }
        }
        if hasAggregate {
            for name in exactNames {
                let candidate = directoryPath == "/" ? "/\(name)" : "\(directoryPath)/\(name)"
                if access(candidate, F_OK) == 0 { return true }
            }
        }
        return false
    }

    private static func satisfiesMarkerRule(
        _ rule: MarkerRule,
        node: FileNode,
        path: String,
        parent: FileNode,
        parentPath: String
    ) -> Bool {
        if hasMarker(
            in: parent, directoryPath: parentPath,
            exactNames: rule.parentExact, suffixes: rule.parentSuffixes)
        {
            return true
        }
        if !rule.childExact.isEmpty,
            hasMarker(in: node, directoryPath: path, exactNames: rule.childExact)
        {
            return true
        }
        return false
    }

    private static func classifyDirectory(
        _ node: FileNode,
        parent: FileNode,
        parentPath: String,
        components: [String],
        path: String,
        now: Date
    ) -> Recommendation? {
        guard node.size > 0 else { return nil }

        if isUserTrash(components: components) {
            return Recommendation(
                title: "Empty the Trash",
                detail: "\(node.fileCount.formatted()) items already marked for deletion. "
                    + "Emptying is permanent.",
                path: path, size: node.size, tier: .safe, symbolName: "trash.fill",
                family: .trash, action: .emptyTrash)
        }

        if let match = mediaToolCaches(node, components: components, path: path) {
            return match
        }

        if let match = browserProfileCaches(node, components: components, path: path) {
            return match
        }

        // Xcode's regenerable caches and device symbols under Library/Developer/Xcode.
        // Checked against a strict allowlist before generic directory rules so DerivedData
        // gets Xcode-specific copy, while irreplaceable siblings such as Archives and
        // UserData (and any unknown future Xcode directory) are never offered.
        let count = components.count
        if count >= 4,
            components[count - 4] == "Library",
            components[count - 3] == "Developer",
            components[count - 2] == "Xcode"
        {
            let leaf = components[count - 1]
            guard regenerableXcodeDirectories.contains(leaf),
                node.size >= minimumDirectoryRecommendationSize
            else { return nil }
            return Recommendation(
                title: "Xcode \(leaf)",
                detail: "Xcode build data, device symbols, and caches that Xcode rebuilds or "
                    + "re-downloads on demand.",
                path: path, size: node.size, tier: .safe,
                symbolName: "wrench.and.screwdriver.fill",
                family: .directory(named: leaf))
        }

        if let name = components.last, regenerableDirectories.contains(name) {
            guard node.size >= minimumDirectoryRecommendationSize else { return nil }
            if let rule = markerRules[name],
                !satisfiesMarkerRule(
                    rule, node: node, path: path, parent: parent, parentPath: parentPath)
            {
                return nil
            }
            let project = components.count >= 2 ? components[components.count - 2] : "this project"
            let tier: Recommendation.Tier = reviewOnlyDirectories.contains(name) ? .review : .safe
            let detail: String
            switch name {
            case ".venv", "venv":
                detail = "Python virtual environment — verify you can recreate it from project requirements before removing."
            case ".tox":
                detail = "Tox test environment — recreated on the next tox run, but review first if customised."
            case ".gradle":
                detail = "Gradle cache directory — review first; rebuilding re-downloads dependencies."
            default:
                detail = "Build artefacts — your toolchain will regenerate these on next build."
            }
            return Recommendation(
                title: "\(name) in \(project)",
                detail: detail,
                path: path, size: node.size, tier: tier, symbolName: "hammer.fill",
                family: .directory(named: name))
        }

        return nil
    }

    static func isUserTrash(components: [String]) -> Bool {
        guard components.count == 3, components[2] == ".Trash" else { return false }
        return components[0] == "Users" || components[0] == "home"
    }

    private static func mediaToolCaches(
        _ node: FileNode, components: [String], path: String
    ) -> Recommendation? {
        guard let name = components.last, node.size > 0 else { return nil }

        func made(
            _ title: String, _ detail: String, _ tier: Recommendation.Tier, _ symbol: String,
            key: String, plural: String, scope: String
        ) -> Recommendation {
            Recommendation(
                title: title, detail: detail, path: path, size: node.size, tier: tier,
                symbolName: symbol,
                family: Recommendation.Family(key: key, plural: plural, scope: scope))
        }

        let count = components.count
        if count >= 6,
            components[0] == "Users",
            components[count - 5] == "Library",
            components[count - 4] == "Application Support",
            components[count - 3] == "Adobe",
            components[count - 2] == "Common",
            name == "Media Cache Files" || name == "Media Cache"
        {
            return made(
                "Adobe media cache",
                "Decoded audio and video that Premiere and After Effects rebuild on import.",
                .safe, "film.stack",
                key: "adobe-media-cache", plural: "Adobe media caches", scope: "places")
        }

        if (count >= 3 && components[count - 3] == "Library" && components[count - 2] == "Caches"
            && name == "Adobe Camera Raw")
            || (count >= 5 && components[count - 5] == "Library" && components[count - 4] == "Caches"
                && components[count - 3] == "Adobe" && components[count - 2] == "Camera Raw"
                && name == "Cache")
        {
            return made(
                "Camera Raw cache",
                "Decoded RAW previews Lightroom and Photoshop rebuild as you browse.",
                .safe, "camera.filters",
                key: "camera-raw-cache", plural: "Camera Raw caches", scope: "places")
        }

        if name.hasPrefix("Adobe After Effects Disk Cache"), name.hasSuffix(".noindex") {
            return made(
                "After Effects disk cache",
                "Cached preview frames After Effects re-renders as you scrub.",
                .safe, "square.stack.3d.down.right.fill",
                key: "ae-disk-cache", plural: "After Effects disk caches", scope: "places")
        }

        if name == "Adobe Premiere Pro Preview Files"
            || name == "Adobe Premiere Pro Video Previews"
            || name == "Adobe Premiere Pro Audio Previews"
        {
            let project = count >= 2 ? components[count - 2] : "this project"
            return made(
                "Preview files in \(project)",
                "Rendered timeline previews Premiere recreates when you render again.",
                .safe, "rectangle.stack.fill",
                key: "premiere-previews", plural: "Premiere preview files", scope: "projects")
        }

        if name.hasSuffix(" Smart Previews.lrdata") {
            return made(
                "Smart previews for \(catalogName(from: name, suffix: " Smart Previews.lrdata"))",
                "Lossy copies that let you edit with the originals offline. Rebuilding them "
                    + "needs the originals back.",
                .review, "photo.stack",
                key: "lightroom-smart-previews", plural: "Lightroom smart previews",
                scope: "catalogs")
        }
        if name.hasSuffix(" Previews.lrdata") {
            return made(
                "Previews for \(catalogName(from: name, suffix: " Previews.lrdata"))",
                "Thumbnail and preview cache Lightroom rebuilds as you browse.",
                .safe, "photo.stack",
                key: "lightroom-previews", plural: "Lightroom preview caches", scope: "catalogs")
        }

        if name == "CacheClip" || name == "OptimizedMedia" {
            return made(
                "Resolve render cache",
                "Cached renders Resolve rebuilds when you reopen the timeline.",
                .safe, "wand.and.rays",
                key: "resolve-cache", plural: "Resolve render caches", scope: "places")
        }
        if name == "ProxyMedia" {
            return made(
                "Resolve proxy media",
                "Proxies Resolve rebuilds from the original footage, if the originals are "
                    + "still online.",
                .review, "wand.and.rays",
                key: "resolve-proxy", plural: "Resolve proxy media", scope: "places")
        }

        return nil
    }

    private static func catalogName(from name: String, suffix: String) -> String {
        String(name.dropLast(suffix.count))
    }

    /// Chromium's compiled-JavaScript, GPU and shader caches, which live in each app's own
    /// profile rather than in `~/Library/Caches`.
    ///
    /// The dangerous part is what sits beside them. `Local Storage`, `IndexedDB`,
    /// `Local Extension Settings` and `Service Worker/Database` are all substantial and all
    /// hold real state, so a rule that reaches one directory too far logs the user out of
    /// everything. Hence exact names, and `Cache_Data` matched only inside `Cache` rather than
    /// `Cache` itself.
    private static func browserProfileCaches(
        _ node: FileNode, components: [String], path: String
    ) -> Recommendation? {
        guard let name = components.last, node.size >= minimumDirectoryRecommendationSize else {
            return nil
        }

        let parent = components.count >= 2 ? components[components.count - 2] : nil
        let isCache =
            rebuildableChromiumCaches.contains(name)
            || (name == "Cache_Data" && parent == "Cache")
            || ((name == "CacheStorage" || name == "ScriptCache") && parent == "Service Worker")
        guard isCache else { return nil }

        // Only check container ancestry after the cheap leaf-name test matches.
        guard let app = appName(inside: components) else { return nil }
        return Recommendation(
            title: "\(name) in \(app)",
            detail: "Compiled scripts and shaders the app rebuilds on next launch, costing a "
                + "second or two once.",
            path: path, size: node.size, tier: .safe, symbolName: "bolt.horizontal.fill",
            family: Recommendation.Family(
                key: "chromium-profile-cache", plural: "rebuildable app caches", scope: "apps"))
    }

    private static let rebuildableChromiumCaches: Set<String> = [
        "Code Cache", "GPUCache", "DawnGraphiteCache", "DawnWebGPUCache", "GrShaderCache",
        "ShaderCache", "CachedData", "component_crx_cache",
    ]

    private static func appName(inside components: [String]) -> String? {
        for index in stride(from: components.count - 1, through: 0, by: -1) {
            let comp = components[index]
            if comp == "Application Support" || comp == "Containers" || comp == "Group Containers" {
                return index + 1 < components.count ? components[index + 1] : nil
            }
        }
        return nil
    }

    private static func classifyFile(
        _ node: FileNode, path: String, components: [String], now: Date
    ) -> Recommendation? {
        guard node.size >= largeFileThreshold else { return nil }

        let isDownload = components.contains("Downloads")
        let age = node.accessTime.map { now.timeIntervalSince($0) }
        let threshold = isDownload ? downloadStaleInterval : staleInterval

        // Access time is unreliable — volumes mounted `noatime` never update it, and some
        // backup tools touch every file. So an unknown or recent date is never treated as
        // evidence for deletion; only a confidently old one produces a suggestion.
        guard let age, age > threshold else { return nil }

        let months = Int(age / (30 * 24 * 3600))
        return Recommendation(
            title: node.name,
            detail: isDownload
                ? "Downloaded file, not opened in about \(months) months."
                : "Large file, not opened in about \(months) months.",
            path: path, size: node.size, tier: .review,
            symbolName: isDownload ? "arrow.down.circle.fill" : "doc.fill",
            family: isDownload ? .staleDownloads : .staleFiles)
    }
}

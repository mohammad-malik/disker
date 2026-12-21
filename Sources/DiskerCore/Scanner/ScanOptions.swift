import Foundation

public struct ScanOptions: Sendable {
    /// Files smaller than this are folded into an aggregate node rather than retained
    /// individually. 1 MB keeps a full-volume tree to a manageable size while preserving
    /// every file large enough to be worth acting on.
    public var smallFileThreshold: UInt64

    /// Upper bound on retained children per directory. Guards against pathological
    /// directories (caches with 100k entries) blowing up memory and the chart alike.
    public var maxChildrenPerDirectory: Int

    /// Threads traversing directories.
    ///
    /// Measurement says traversal is bound by syscall *latency*, so threads spend most of
    /// their time blocked and oversubscribing the cores is the right move. A full scan of a
    /// 204 GB volume went 49.6s on one thread, 13.5s on four, and ~9s from eight upward; past
    /// about twenty it turns back down as contention takes over.
    ///
    /// Hence twice the core count, capped: the cap keeps a many-core machine off the far
    /// side of that curve, and the floor keeps a small one from crawling.
    public var workerCount: Int

    /// Stay on the volume we started on. Without this, scanning `/` follows the
    /// `/System/Volumes/Data` firmlink and reports roughly double the real usage.
    public var stayOnDevice: Bool

    /// Directories never descended into. These are either synthetic, volatile, or
    /// separately accounted for, and traversing them yields misleading numbers.
    public var excludedPaths: Set<String>

    /// When `true` (e.g. Full Disk Access is not granted), skip TCC-protected locations
    /// instead of calling `open(2)` on them and triggering macOS permission prompts or
    /// multi-second stalls. Skipped locations are flagged `.inaccessible` and counted in
    /// `ScanResult.inaccessibleCount`.
    public var skipTCCProtectedLocations: Bool

    /// Prefixes treated as home-directory containers when matching TCC-protected user
    /// locations. Defaults to `["/Users/"]`; overridable in tests for fixture directories.
    var tccUsersPrefixes: [String]

    /// Coalescing interval for `ProgressReporter`. Defaults to 125 ms (~8 Hz); overridable
    /// in tests to observe per-directory traversal ordering.
    var progressIntervalNanoseconds: UInt64

    public init(
        smallFileThreshold: UInt64 = 1024 * 1024,
        maxChildrenPerDirectory: Int = 256,
        workerCount: Int = min(16, max(4, ProcessInfo.processInfo.activeProcessorCount * 2)),
        stayOnDevice: Bool = true,
        excludedPaths: Set<String> = ScanOptions.defaultExclusions,
        skipTCCProtectedLocations: Bool = false
    ) {
        self.smallFileThreshold = smallFileThreshold
        self.maxChildrenPerDirectory = maxChildrenPerDirectory
        self.workerCount = workerCount
        self.stayOnDevice = stayOnDevice
        self.excludedPaths = excludedPaths
        self.skipTCCProtectedLocations = skipTCCProtectedLocations
        self.tccUsersPrefixes = ["/Users/"]
        self.progressIntervalNanoseconds = 125_000_000
    }

    public static let defaultExclusions: Set<String> = [
        "/dev",
        "/net",
        "/home",
        "/Volumes",
        "/System/Volumes/VM",          // swap; transient and not user-reclaimable
        "/System/Volumes/Preboot",
        "/System/Volumes/Recovery",
        "/System/Volumes/Update",
        "/System/Volumes/Hardware",
        "/System/Volumes/xarts",
        "/System/Volumes/iSCPreboot",
        "/System/Volumes/BaseSystem",
        "/.Spotlight-V100",
        "/.fseventsd",
        "/.DocumentRevisions-V100",
        "/.MobileBackups",             // Time Machine local snapshots; reported separately
    ]

    /// Expands `excludedPaths` so rules written against `/` match identically when scanning
    /// `/System/Volumes/Data` (and vice versa). Built once per scan so traversal stays O(1).
    public func normalizedExcludedPaths() -> Set<String> {
        let dataPrefix = "/System/Volumes/Data"
        var expanded = excludedPaths
        for path in excludedPaths {
            if path.hasPrefix(dataPrefix) {
                let nextIndex = path.index(path.startIndex, offsetBy: dataPrefix.count)
                if nextIndex == path.endIndex {
                    expanded.insert("/")
                } else if path[nextIndex] == "/" {
                    expanded.insert(String(path[nextIndex...]))
                }
            } else if path.hasPrefix("/") {
                expanded.insert(dataPrefix + path)
            }
        }
        return expanded
    }

    /// Strips `/System/Volumes/Data` from a path when it appears as a complete path prefix.
    public static func stripDataVolumePrefix(_ path: String) -> String {
        let dataPrefix = "/System/Volumes/Data"
        guard path.hasPrefix(dataPrefix) else { return path }
        let nextIndex = path.index(path.startIndex, offsetBy: dataPrefix.count)
        if nextIndex == path.endIndex { return "/" }
        guard path[nextIndex] == "/" else { return path }
        return String(path[nextIndex...])
    }

    /// Locations under `/Users/<account>/` that either raise modal TCC permission dialogs
    /// (Documents, Desktop, Downloads, Music, Photos) or are gated by Full Disk Access
    /// (Mail, Messages, Safari, Calendars, etc.).
    public static let tccProtectedUserRelativePaths: Set<String> = [
        "Desktop",
        "Documents",
        "Downloads",
        "Music",
        "Library/Mobile Documents",
        "Library/CloudStorage",
        "Library/Mail",
        "Library/Messages",
        "Library/Safari",
        "Library/Calendars",
        "Library/Contacts",
        "Library/Reminders",
        "Library/HomeKit",
        "Library/Cookies",
        "Library/IdentityServices",
        "Library/PersonalizationPortrait",
        "Library/Suggestions",
        "Library/Metadata/CoreSpotlight",
        "Library/Application Support/AddressBook",
        "Library/Application Support/CallHistoryDB",
        "Library/Application Support/CallHistoryTransactions",
        "Library/Application Support/com.apple.TCC",
        "Library/Application Support/MobileSync",
        "Library/Application Support/FileProvider",
        "Library/Containers/com.apple.mail",
        "Library/Containers/com.apple.Safari",
        "Library/Containers/com.apple.Photos",
        "Library/Containers/com.apple.Notes",
        "Library/Group Containers/group.com.apple.notes",
        "Library/Group Containers/group.com.apple.stocks",
    ]

    /// Bundle extensions whose interiors trigger Photos/Music/TV TCC prompts when opened
    /// without Full Disk Access.
    private static let tccProtectedBundleSuffixes: [String] = [
        ".photoslibrary",
        ".photolibrary",
        ".musiclibrary",
        ".tvlibrary",
    ]

    /// System-wide TCC-protected paths outside user home directories.
    private static let tccProtectedSystemPaths: Set<String> = [
        "/Library/Application Support/com.apple.TCC",
    ]

    /// Returns `true` if opening `rawPath` without Full Disk Access would trigger a macOS
    /// TCC prompt or fail behind an FDA gate.
    public func isTCCProtected(_ rawPath: String) -> Bool {
        let normalized = Self.stripDataVolumePrefix(rawPath)
        if Self.tccProtectedSystemPaths.contains(normalized) { return true }

        for suffix in Self.tccProtectedBundleSuffixes {
            if normalized.hasSuffix(suffix) { return true }
        }

        for prefix in tccUsersPrefixes {
            guard normalized.hasPrefix(prefix) else { continue }
            let afterPrefix = normalized.dropFirst(prefix.count)
            // Find the slash separating `<account>` from the relative path inside home.
            guard let slash = afterPrefix.firstIndex(of: "/") else { return false }
            let relative = String(afterPrefix[afterPrefix.index(after: slash)...])
            if Self.tccProtectedUserRelativePaths.contains(relative) {
                return true
            }
        }
        return false
    }
}

/// Per-top-level entry progress reported during a live scan so the UI can stream
/// provisional chart wedges and sidebar sizes with stable ordering.
public struct TopLevelProgress: Sendable, Identifiable, Equatable {
    public var id: String { name }
    public let name: String
    public let bytes: UInt64
    public let files: Int
    public let isDirectory: Bool
    /// Deterministic rank assigned when the scan root was read.
    public let order: Int

    public init(name: String, bytes: UInt64, files: Int, isDirectory: Bool, order: Int) {
        self.name = name
        self.bytes = bytes
        self.files = files
        self.isDirectory = isDirectory
        self.order = order
    }
}

/// Incremental scan progress, delivered at a coalesced rate (5–10 Hz) so the UI can show
/// live counts and provisional chart data without flooding the main actor.
public struct ScanProgress: Sendable {
    public let filesScanned: Int
    public let bytesScanned: UInt64
    /// Most recent directory visited — shown as the scrolling status line.
    public let currentPath: String
    /// Per-top-level-entry live byte counters for progressive UI rendering.
    public let topLevelEntries: [TopLevelProgress]
    /// Monotonically increasing sequence number assigned inside `ProgressReporter`'s lock so
    /// out-of-order hops to the main actor can be dropped cleanly.
    public let sequence: UInt64

    public init(
        filesScanned: Int,
        bytesScanned: UInt64,
        currentPath: String,
        topLevelEntries: [TopLevelProgress] = [],
        sequence: UInt64 = 0
    ) {
        self.filesScanned = filesScanned
        self.bytesScanned = bytesScanned
        self.currentPath = currentPath
        self.topLevelEntries = topLevelEntries
        self.sequence = sequence
    }
}

public struct ScanResult: Sendable {
    public let root: FileNode
    public let rootPath: String
    public let duration: TimeInterval
    /// Directories that could not be read. Non-zero almost always means Full Disk Access
    /// is missing, and means the reported total is a lower bound.
    public let inaccessibleCount: Int
    /// Bytes not counted because another path already claimed the same inode.
    public let deduplicatedBytes: UInt64

    public init(
        root: FileNode,
        rootPath: String,
        duration: TimeInterval,
        inaccessibleCount: Int,
        deduplicatedBytes: UInt64
    ) {
        self.root = root
        self.rootPath = rootPath
        self.duration = duration
        self.inaccessibleCount = inaccessibleCount
        self.deduplicatedBytes = deduplicatedBytes
    }
}

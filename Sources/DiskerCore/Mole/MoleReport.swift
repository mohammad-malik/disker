import Foundation

/// How Mole marks a line, which decides whether it counts toward what will be removed.
///
/// Mole 1.72 prints several kinds of row under each section and only one of them is cleaned.
/// Summing them all is how a "13.42 GB" OrbStack data folder that Mole merely *mentions* would
/// end up in a reclaimable total.
public enum MoleItemKind: String, Sendable, Codable {
    /// `○` (1.72) or `→` (1.43): removed by a real run.
    case cleanable
    /// `◎`: flagged for the user to look at; Mole leaves it alone.
    case review
    /// `⊙`: a hint, such as a large folder or a separate command to run. Never removed.
    case info
}

public struct MoleItem: Sendable, Identifiable, Codable, Hashable {
    public var id: String { name + "|" + (detail ?? "") }
    public let name: String
    /// Bytes, when Mole printed a size. Zero for rows such as "npm cache · would clean".
    public let size: UInt64
    public let kind: MoleItemKind
    /// What followed the name, e.g. "11 items" or "review before removing".
    public let detail: String?

    public init(name: String, size: UInt64, kind: MoleItemKind = .cleanable, detail: String? = nil) {
        self.name = name
        self.size = size
        self.kind = kind
        self.detail = detail
    }

    private enum CodingKeys: String, CodingKey {
        case name, size, kind, detail
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        name = try container.decode(String.self, forKey: .name)
        size = try container.decode(UInt64.self, forKey: .size)
        kind = try container.decodeIfPresent(MoleItemKind.self, forKey: .kind) ?? .cleanable
        detail = try container.decodeIfPresent(String.self, forKey: .detail)
    }
}

public struct MoleCategory: Sendable, Identifiable, Codable, Hashable {
    public var id: String { name }
    public let name: String
    public let items: [MoleItem]

    /// Only what a real run removes.
    public var totalSize: UInt64 {
        items.filter { $0.kind == .cleanable }.reduce(0) { $0 &+ $1.size }
    }

    public init(name: String, items: [MoleItem]) {
        self.name = name
        self.items = items
    }
}

/// The headline figure Mole prints at the end of a run, e.g.
/// "Potential space: 1.03GB · 84 items" or "Would free approximately: 4.42GB | Items: 52".
public struct MoleSummary: Sendable, Codable, Hashable {
    public let bytes: UInt64
    public let itemCount: Int?
    /// Mole appends `+` when some sizes could not be measured, so the figure is a lower bound.
    public let isLowerBound: Bool

    public init(bytes: UInt64, itemCount: Int?, isLowerBound: Bool = false) {
        self.bytes = bytes
        self.itemCount = itemCount
        self.isLowerBound = isLowerBound
    }
}

/// Outcome of a Mole clean preview, as cached and shown outside the Clean Up page.
///
/// `unparseable` is a first-class result rather than an error: Mole's output is meant for
/// people, not programs, and a changed format must read as "couldn't read it" rather than as
/// an invented reclaimable figure in front of a destructive button.
public enum MoleReport: Sendable, Codable {
    case parsed(categories: [MoleCategory], totalReclaimable: UInt64)
    case unparseable(reason: String)

    public var categories: [MoleCategory] {
        if case .parsed(let categories, _) = self { return categories }
        return []
    }

    public var totalReclaimable: UInt64 {
        if case .parsed(_, let total) = self { return total }
        return 0
    }
}

/// One path from a preview: a line of `clean-list.txt`, a purge candidate, an installer, or
/// a row of an uninstall plan.
public struct MolePathEntry: Sendable, Identifiable, Hashable {
    public var id: String { section + "|" + path }
    public let section: String
    public let path: String
    public let size: UInt64?
    /// Set when Mole counted this path's bytes under a parent already in the list. Shown
    /// nested under that parent, and never added to a total a second time.
    public let coveredBy: String?
    /// Uninstall: the app this row belongs to, from the plan's per-app header.
    public let group: String?

    public init(
        section: String, path: String, size: UInt64?, coveredBy: String? = nil, group: String? = nil
    ) {
        self.section = section
        self.path = path
        self.size = size
        self.coveredBy = coveredBy
        self.group = group
    }
}

/// Something the user should know before running, read out of Mole's own words.
public enum MoleNote: Sendable, Hashable {
    /// System-level steps need an administrator password and Mole skips them when it is run
    /// without a terminal.
    case adminStepsSkipped
    /// Mole will empty the Trash as part of Clean, and how many items it holds.
    case emptiesTrash(items: Int?)
}

/// A complete dry run: what Mole printed, what it would remove, and the totals it claims.
public struct MolePreview: Sendable {
    public let operation: MoleOperation
    public let takenAt: Date
    /// Rows from Mole's output, by section.
    public let categories: [MoleCategory]
    /// Concrete paths, where Mole lists them.
    public let paths: [MolePathEntry]
    public let summary: MoleSummary?
    public let notes: [MoleNote]
    /// Mole's output with colour codes removed, for "Show Details".
    public let log: String
    /// Installers and Uninstall: each path Disker may remove, as it was when the preview saw
    /// it. A path that no longer matches at run time was replaced, and is left alone.
    public let identities: [String: FileIdentity]

    public init(
        operation: MoleOperation, takenAt: Date = Date(), categories: [MoleCategory],
        paths: [MolePathEntry], summary: MoleSummary?, notes: [MoleNote], log: String,
        identities: [String: FileIdentity] = [:]
    ) {
        self.operation = operation
        self.takenAt = takenAt
        self.categories = categories
        self.paths = paths
        self.summary = summary
        self.notes = notes
        self.log = log
        self.identities = identities
    }

    /// The bytes a run would remove, preferring Mole's own headline over a sum of rows.
    public var reclaimableBytes: UInt64 {
        if let summary { return summary.bytes }
        let fromPaths = paths.filter { $0.coveredBy == nil }.reduce(UInt64(0)) { $0 &+ ($1.size ?? 0) }
        let fromRows = categories.reduce(UInt64(0)) { $0 &+ $1.totalSize }
        return max(fromPaths, fromRows)
    }

    public var itemCount: Int {
        summary?.itemCount ?? max(paths.filter { $0.coveredBy == nil }.count,
            categories.reduce(0) { $0 + $1.items.filter { $0.kind == .cleanable }.count })
    }

    /// Nothing to do. Distinct from a failure: a clean Mac is a real answer.
    public var isEmpty: Bool {
        reclaimableBytes == 0 && paths.isEmpty
            && !categories.contains { $0.items.contains { $0.kind == .cleanable } }
    }

    public var report: MoleReport {
        .parsed(categories: categories, totalReclaimable: reclaimableBytes)
    }
}

// MARK: - Whether a preview can be acted on

extension MolePreview {

    /// The sections of an uninstall plan, as Disker files Mole's rows.
    public enum UninstallSection {
        /// `✓` rows: the app and the leftovers that go with it.
        public static let removed = "Files to be removed"
        /// `System:` rows, outside the home folder: removed too, with an administrator password.
        public static let system = "System files"
        /// `Review only:` rows, such as package receipts. Mole lists them and leaves them.
        public static let reviewOnly = "Left in place"
        /// Personal data Mole keeps unless asked otherwise.
        public static let kept = "Personal data kept"
    }

    /// A row of an uninstall plan that is removed, as opposed to one that is kept or only
    /// shown for review.
    public static func isUninstallRemoval(_ entry: MolePathEntry) -> Bool {
        entry.section == UninstallSection.removed || entry.section == UninstallSection.system
    }

    /// The bytes the Review table itself lists. Clean counts each listed path once, plus
    /// Mole's own rows for any section with no paths in its file list; Purge counts its
    /// folders.
    public var accountedBytes: UInt64 {
        let fromPaths = paths.filter { $0.coveredBy == nil }.reduce(UInt64(0)) { $0 &+ ($1.size ?? 0) }
        switch operation {
        case .clean:
            let sectionsWithPaths = Set(paths.map(\.section))
            let fromRows = categories.filter { !sectionsWithPaths.contains($0.name) }
                .reduce(UInt64(0)) { $0 &+ $1.totalSize }
            return fromPaths &+ fromRows
        case .purge:
            return fromPaths
        case .uninstall, .installer, .optimize:
            return reclaimableBytes
        }
    }

    /// Why this preview must not be run or handed to Terminal, in words for the Review
    /// footer. Nil when it may.
    ///
    /// A confirmation quotes a figure; the table is what the user actually reviewed. When
    /// Mole's figure is well above what the table adds up to, something the user was never
    /// shown would go too, so the run is refused rather than trusted.
    public var executionBlocker: String? {
        switch operation {
        case .clean, .purge:
            if operation == .purge, paths.isEmpty {
                return "Mole didn't list the folders it would delete."
            }
            if isEmpty { return "There's nothing to remove." }
            let advertised = reclaimableBytes
            let accounted = accountedBytes
            if advertised > accounted &+ max(accounted / 50, 1_000_000) {
                return "Mole's total (\(advertised.formattedBytes)) is more than the items listed here "
                    + "add up to (\(accounted.formattedBytes)), so this list may be incomplete. "
                    + "Updating Mole usually fixes this."
            }
            return nil
        case .uninstall:
            guard paths.contains(where: Self.isUninstallRemoval) else {
                return "Disker couldn't find what Mole would remove in its plan."
            }
            return nil
        case .installer:
            return paths.isEmpty ? "There are no installers to remove." : nil
        case .optimize:
            return categories.isEmpty ? "Mole has nothing to optimize." : nil
        }
    }

    /// Uninstall: whether every selected app's bundle is among the rows Mole would remove,
    /// so the plan is about the apps the user chose and not a namesake.
    public func coversApps(_ appPaths: [String]) -> Bool {
        guard operation == .uninstall, !appPaths.isEmpty else { return false }
        func canonical(_ path: String) -> String {
            var value = URL(fileURLWithPath: path).resolvingSymlinksInPath().path
            while value.count > 1, value.hasSuffix("/") { value.removeLast() }
            return value
        }
        let removals = Set(paths.filter(Self.isUninstallRemoval).map { canonical($0.path) })
        return appPaths.allSatisfy { removals.contains(canonical($0)) }
    }
}

import Foundation

/// One installed app, as `mole uninstall --list` reports it.
///
/// `uninstallName` is the exact argument `mole uninstall` accepts: the app's name for ordinary
/// apps, the cask token for Homebrew ones. It is passed to Mole as a single argument, spaces
/// and all.
public struct MoleApp: Sendable, Identifiable, Hashable, Decodable {
    public var id: String { path }
    public let name: String
    public let bundleID: String?
    /// "App" or "Homebrew".
    public let source: String
    public let uninstallName: String
    public let path: String
    /// Mole's own size string ("651.0MB", or "--" when it did not measure).
    public let sizeText: String?

    public var size: UInt64? { sizeText.flatMap { MoleOutputParser.bytes(from: $0) } }
    public var isHomebrew: Bool { source.caseInsensitiveCompare("Homebrew") == .orderedSame }

    enum CodingKeys: String, CodingKey {
        case name
        case bundleID = "bundle_id"
        case source
        case uninstallName = "uninstall_name"
        case path
        case sizeText = "size"
    }

    public init(
        name: String, bundleID: String?, source: String, uninstallName: String, path: String,
        sizeText: String?
    ) {
        self.name = name
        self.bundleID = bundleID
        self.source = source
        self.uninstallName = uninstallName
        self.path = path
        self.sizeText = sizeText
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        name = try container.decode(String.self, forKey: .name)
        bundleID = try container.decodeIfPresent(String.self, forKey: .bundleID)
        source = try container.decodeIfPresent(String.self, forKey: .source) ?? "App"
        path = try container.decode(String.self, forKey: .path)
        uninstallName = try container.decodeIfPresent(String.self, forKey: .uninstallName) ?? name
        sizeText = try container.decodeIfPresent(String.self, forKey: .sizeText)
    }

    /// Whether the name can go to Mole as an argument. One that starts with `-` would be read
    /// as an option, and control characters have no business in an app name.
    public var hasSafeUninstallName: Bool {
        let name = uninstallName
        return !name.trimmingCharacters(in: .whitespaces).isEmpty && !name.hasPrefix("-")
            && !name.unicodeScalars.contains { CharacterSet.controlCharacters.contains($0) }
    }

    /// Apple's own apps, which macOS needs or reinstalls: anything under `/System`, and
    /// anything with an Apple bundle identifier.
    public var isSystemApp: Bool {
        let path = Self.canonical(self.path)
        if path.hasPrefix("/System/") && !path.hasPrefix("/System/Volumes/Data/") { return true }
        return bundleID?.lowercased().hasPrefix("com.apple.") == true
    }

    /// The list Disker offers: apps it can pass to Mole safely, without Disker itself and
    /// without Apple's own apps. Disker is matched by bundle identifier and by its real
    /// location, so a copy reached through a link is still recognised.
    public static func offerable(
        _ apps: [MoleApp], excludingBundleID bundleID: String?, path: String
    ) -> [MoleApp] {
        let own = canonical(path)
        return apps.filter { app in
            guard app.hasSafeUninstallName, !app.isSystemApp else { return false }
            if let bundleID, !bundleID.isEmpty, app.bundleID == bundleID { return false }
            return canonical(app.path) != own
        }
    }

    static func canonical(_ path: String) -> String {
        var value = URL(fileURLWithPath: path).resolvingSymlinksInPath().path
        while value.count > 1, value.hasSuffix("/") { value.removeLast() }
        return value
    }

    /// Decodes the JSON array. Anything else (an old Mole printing a text table) is nil.
    public static func decodeList(_ output: String) -> [MoleApp]? {
        guard let start = output.firstIndex(of: "["), let end = output.lastIndex(of: "]") else {
            return nil
        }
        let json = Data(output[start...end].utf8)
        return try? JSONDecoder().decode([MoleApp].self, from: json)
    }
}

/// `mole history --json`: one entry per past run.
public struct MoleHistory: Sendable, Decodable {
    public struct Session: Sendable, Decodable, Identifiable, Hashable {
        public var id: String { (runID ?? "") + command + startedAt }
        public let command: String
        public let runID: String?
        public let startedAt: String
        public let endedAt: String?
        public let items: Int
        public let sizeText: String
        public let actions: Actions?

        public struct Actions: Sendable, Decodable, Hashable {
            public let removed: Int?
            public let trashed: Int?
            public let skipped: Int?
            public let failed: Int?
        }

        enum CodingKeys: String, CodingKey {
            case command
            case runID = "run_id"
            case startedAt = "started_at"
            case endedAt = "ended_at"
            case items
            case sizeText = "size"
            case actions
        }

        public var size: UInt64 { MoleOutputParser.bytes(from: sizeText) ?? 0 }
        /// Previews and listings are recorded too; only real runs are history worth showing.
        public var isRealRun: Bool { !command.hasSuffix("dry-run") && items > 0 }

        public var startDate: Date? {
            let formatter = DateFormatter()
            formatter.locale = Locale(identifier: "en_US_POSIX")
            formatter.dateFormat = "yyyy-MM-dd HH:mm:ss"
            return formatter.date(from: startedAt)
        }
    }

    public let sessions: [Session]

    public static func decode(_ output: String) -> MoleHistory? {
        guard let start = output.firstIndex(of: "{"), let end = output.lastIndex(of: "}") else {
            return nil
        }
        return try? JSONDecoder().decode(MoleHistory.self, from: Data(output[start...end].utf8))
    }
}

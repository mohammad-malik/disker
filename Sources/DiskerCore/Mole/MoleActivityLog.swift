import Foundation

/// Mole's own record of what a real run did, read while it runs.
///
/// Mole writes one line per path to `operations.log` as it goes:
///
///     [2026-12-21 06:03:38] [clean run=2026…] REMOVED /Users/me/Library/Caches/x (3.4MB)
///     [2026-12-21 06:03:40] [clean run=2026…] SKIPPED /Users/me/Library/Caches/y (protected)
///     # ========== clean run=2026… session ended at 2026-12-21 06:03:58, 263 items, 4.57GB ==========
///
/// That is a far better progress source than its terminal output, which redraws spinners in
/// place: it names each path, its size and the outcome, in a format that has been stable
/// across versions. Disker notes the file's length before starting and reads only what was
/// appended after it.
public struct MoleActivityLog: Sendable {

    public enum Action: String, Sendable {
        case removed = "REMOVED"
        case trashed = "TRASHED"
        case skipped = "SKIPPED"
        case failed = "FAILED"
        case other
    }

    public struct Event: Sendable, Hashable {
        public let command: String
        /// The `run=` token Mole tags each line with, when it does.
        public let runID: String?
        public let action: Action
        public let path: String
        /// Bytes for removals; nil for skips, whose parenthesis holds a reason instead.
        public let size: UInt64?
        public let note: String?
    }

    public struct SessionEnd: Sendable, Hashable {
        public let command: String
        public let runID: String?
        public let items: Int
        public let bytes: UInt64
    }

    public let url: URL

    public init(url: URL) {
        self.url = url
    }

    /// Mole 1.72 logs under `~/Library/Logs/mole`; older releases used `~/.config/mole`.
    public static func current(home: String = NSHomeDirectory()) -> MoleActivityLog {
        let modern = URL(fileURLWithPath: home).appendingPathComponent("Library/Logs/mole/operations.log")
        let legacy = URL(fileURLWithPath: home).appendingPathComponent(".config/mole/operations.log")
        if FileManager.default.fileExists(atPath: modern.path)
            || !FileManager.default.fileExists(atPath: legacy.path)
        {
            return MoleActivityLog(url: modern)
        }
        return MoleActivityLog(url: legacy)
    }

    /// Where the file ends now. Everything after this belongs to the run about to start.
    public func endOffset() -> UInt64 {
        let attributes = try? FileManager.default.attributesOfItem(atPath: url.path)
        return (attributes?[.size] as? NSNumber)?.uint64Value ?? 0
    }

    /// Lines appended since `offset`, and the offset to read from next time. A partial last
    /// line is left for the next read rather than parsed in halves.
    public func read(from offset: UInt64) -> (lines: [String], next: UInt64) {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return ([], offset) }
        defer { try? handle.close() }
        let end = (try? handle.seekToEnd()) ?? offset
        // Rotated or truncated underneath us: start again from the top.
        let start = end < offset ? 0 : offset
        try? handle.seek(toOffset: start)
        guard let data = try? handle.readToEnd(), !data.isEmpty,
            let lastNewline = data.lastIndex(of: 0x0A)
        else { return ([], start) }
        let complete = data[data.startIndex...lastNewline]
        let text = String(decoding: complete, as: UTF8.self)
        return (
            text.split(separator: "\n").map(String.init),
            start + UInt64(complete.count)
        )
    }

    private static let eventPattern = try! NSRegularExpression(
        pattern: "^\\[[^\\]]+\\] \\[([a-z-]+)(?: run=([^\\]\\s]+))?[^\\]]*\\] ([A-Z_]+) (.+?)(?: \\(([^()]*)\\))?$")

    private static let startPattern = try! NSRegularExpression(
        pattern: "^# =+ ([a-z-]+)(?: run=(\\S+))? session started at ")

    private static let endPattern = try! NSRegularExpression(
        pattern: "^# =+ ([a-z-]+)(?: run=(\\S+))? session ended at [^,]+, ([0-9]+) items, (\\S+) =+")

    /// `# ========== clean run=… session started at …`: the command and its run id.
    public static func sessionStart(from line: String) -> (command: String, runID: String?)? {
        let range = NSRange(line.startIndex..<line.endIndex, in: line)
        guard let match = startPattern.firstMatch(in: line, range: range),
            let commandRange = Range(match.range(at: 1), in: line)
        else { return nil }
        return (String(line[commandRange]), Range(match.range(at: 2), in: line).map { String(line[$0]) })
    }

    public static func event(from line: String) -> Event? {
        let range = NSRange(line.startIndex..<line.endIndex, in: line)
        guard let match = eventPattern.firstMatch(in: line, range: range),
            let commandRange = Range(match.range(at: 1), in: line),
            let actionRange = Range(match.range(at: 3), in: line),
            let pathRange = Range(match.range(at: 4), in: line)
        else { return nil }
        let note = Range(match.range(at: 5), in: line).map { String(line[$0]) }
        let action = Action(rawValue: String(line[actionRange])) ?? .other
        return Event(
            command: String(line[commandRange]),
            runID: Range(match.range(at: 2), in: line).map { String(line[$0]) },
            action: action,
            path: String(line[pathRange]),
            size: note.flatMap { MoleOutputParser.bytes(from: $0) },
            note: note)
    }

    public static func sessionEnd(from line: String) -> SessionEnd? {
        let range = NSRange(line.startIndex..<line.endIndex, in: line)
        guard let match = endPattern.firstMatch(in: line, range: range),
            let commandRange = Range(match.range(at: 1), in: line),
            let itemsRange = Range(match.range(at: 3), in: line),
            let sizeRange = Range(match.range(at: 4), in: line)
        else { return nil }
        return SessionEnd(
            command: String(line[commandRange]),
            runID: Range(match.range(at: 2), in: line).map { String(line[$0]) },
            items: Int(line[itemsRange]) ?? 0,
            bytes: MoleOutputParser.bytes(from: String(line[sizeRange])) ?? 0)
    }
}

/// A running total of one real run, built from its log lines.
public struct MoleRunTally: Sendable, Equatable {
    public var removedCount = 0
    public var removedBytes: UInt64 = 0
    public var skippedCount = 0
    public var failedCount = 0
    public var lastPath: String?
    /// Mole's own closing totals, once the session-end line has been written.
    public var sessionEnd: MoleActivityLog.SessionEnd?

    public init() {}

    /// The run these totals belong to: the first session of `command` that starts after
    /// Disker began reading. Lines from any other run are ignored, so a clean started in
    /// Terminal at the same moment is never counted as Disker's.
    public var runID: String?

    /// Whether anything at all has been read for this run. Without it, "0 bytes freed" and
    /// "Disker couldn't tell" look the same.
    public var hasEvidence: Bool {
        sessionEnd != nil || removedCount > 0 || skippedCount > 0 || failedCount > 0
    }

    /// Folds in lines for `command`, and for this run only. A dry run started in Terminal at
    /// the same time writes to the same file under a different tag.
    public mutating func absorb(_ lines: [String], command: String) {
        for line in lines {
            if let start = MoleActivityLog.sessionStart(from: line) {
                if start.command == command, runID == nil { runID = start.runID }
                continue
            }
            if let end = MoleActivityLog.sessionEnd(from: line), end.command == command {
                if belongsToRun(end.runID) { sessionEnd = end }
                continue
            }
            guard let event = MoleActivityLog.event(from: line), event.command == command,
                belongsToRun(event.runID)
            else { continue }
            switch event.action {
            case .removed, .trashed:
                removedCount += 1
                removedBytes &+= event.size ?? 0
                lastPath = event.path
            case .skipped:
                skippedCount += 1
            case .failed:
                failedCount += 1
            case .other:
                break
            }
        }
    }

    /// Adopts the first run id seen when no session-start line named one.
    private mutating func belongsToRun(_ id: String?) -> Bool {
        guard let id else { return true }
        if let runID { return runID == id }
        runID = id
        return true
    }

    public static func == (lhs: MoleRunTally, rhs: MoleRunTally) -> Bool {
        lhs.removedCount == rhs.removedCount && lhs.removedBytes == rhs.removedBytes
            && lhs.skippedCount == rhs.skippedCount && lhs.failedCount == rhs.failedCount
            && lhs.lastPath == rhs.lastPath && lhs.sessionEnd == rhs.sessionEnd
            && lhs.runID == rhs.runID
    }
}

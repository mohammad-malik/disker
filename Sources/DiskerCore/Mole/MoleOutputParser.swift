import Foundation

/// Reads Mole's (ANSI-stripped) output.
///
/// Mole prints for people, and its symbols changed between versions. 1.43.1:
///
///     ➤ User essentials
///       → User app cache 111 items, 913.6MB dry
///
/// 1.72.0:
///
///     ➤ User essentials
///       ○ User app cache · 11 items, 638.3MB dry
///       ◎ Stale login item · ~/Library/LaunchAgents/x.plist · review before removing
///       ⊙ OrbStack data · 13.42GB · ~/Library/Group Containers/…
///     Potential space: 1.03GB · 84 items
///
/// Only `○` and `→` rows are removed by a real run; `◎` and `⊙` are things Mole points at and
/// leaves alone, so they are kept but never summed. Every rule fails closed: a line that does
/// not match is skipped, and output with no sections at all is reported as unreadable rather
/// than as "0 bytes", which would look exactly like a clean Mac.
public enum MoleOutputParser {

    /// Section headers. `➤` in both tested versions; the others are what Mole has used for
    /// the same arrow in other builds and what a terminal font may substitute.
    public static let sectionMarkers: Set<Character> = ["➤", "▸", "▶", "›", "❯"]

    private static let sizePattern = try! NSRegularExpression(
        pattern: "([0-9]+(?:\\.[0-9]+)?)\\s*(TB|GB|MB|KB|kB|B)(\\+)?(?![A-Za-z])")

    /// Trailing item counts such as "111 items" or "142 old items".
    private static let trailingCountPattern = try! NSRegularExpression(
        pattern: "\\s+[0-9]+\\s+(old\\s+)?items?$")

    private static let countPattern = try! NSRegularExpression(
        pattern: "([0-9][0-9,]*)\\s+items?")

    // MARK: - Clean and Optimize

    /// Parses the sectioned output of `clean` and `optimize`.
    public static func parse(_ output: String) -> MoleReport {
        let categories = categories(in: output)
        guard !categories.isEmpty else {
            return .unparseable(
                reason: "Disker couldn't read Mole's preview. Updating Mole usually fixes this.")
        }
        let total = summary(in: output)?.bytes
            ?? categories.reduce(UInt64(0)) { $0 &+ $1.totalSize }
        return .parsed(categories: categories, totalReclaimable: total)
    }

    public static func categories(in output: String) -> [MoleCategory] {
        var categories: [MoleCategory] = []
        var currentName: String?
        var currentItems: [MoleItem] = []
        var sawSection = false

        func flush() {
            guard let name = currentName else { return }
            if !currentItems.isEmpty {
                categories.append(MoleCategory(name: name, items: currentItems))
            }
            currentName = nil
            currentItems = []
        }

        for rawLine in output.split(separator: "\n", omittingEmptySubsequences: false) {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            guard let first = line.first else { continue }

            if sectionMarkers.contains(first) {
                let rest = String(line.dropFirst()).trimmingCharacters(in: .whitespaces)
                // The installer selector puts the same arrow in front of the highlighted row,
                // which is an item, not a section.
                if let next = rest.first, itemKind(for: next) != nil { continue }
                flush()
                currentName = rest
                sawSection = true
                continue
            }
            guard currentName != nil, let kind = itemKind(for: first) else { continue }
            let body = String(line.dropFirst()).trimmingCharacters(in: .whitespaces)
            if body.isEmpty || body.hasPrefix("Nothing to") { continue }
            if let item = parseItem(body, kind: kind) {
                currentItems.append(item)
            }
        }
        flush()
        return sawSection ? categories : []
    }

    static func itemKind(for symbol: Character) -> MoleItemKind? {
        switch symbol {
        case "○", "→", "✓": return .cleanable
        case "◎": return .review
        case "⊙": return .info
        default: return nil
        }
    }

    private static func parseItem(_ body: String, kind: MoleItemKind) -> MoleItem? {
        // 1.72 separates the name from the rest with " · ". 1.43 used commas.
        let name: String
        let rest: String
        if let separator = body.range(of: " · ") {
            name = String(body[..<separator.lowerBound])
            rest = String(body[separator.upperBound...])
        } else {
            var head = body.split(separator: ",", maxSplits: 1).first.map(String.init) ?? body
            head = head.trimmingCharacters(in: .whitespaces)
            let range = NSRange(head.startIndex..<head.endIndex, in: head)
            // Strip a trailing count, and the size too when the line has no comma at all
            // ("Apple Python cache 5.1MB dry" in 1.43).
            head = trailingCountPattern.stringByReplacingMatches(
                in: head, options: [], range: range, withTemplate: "")
            if let sizeMatch = sizePattern.firstMatch(
                in: head, range: NSRange(head.startIndex..<head.endIndex, in: head)),
                let matchRange = Range(sizeMatch.range, in: head)
            {
                head = String(head[..<matchRange.lowerBound])
            }
            name = head.trimmingCharacters(in: .whitespaces)
            rest = String(body.dropFirst(min(body.count, name.count)))
        }

        let trimmedName = name.trimmingCharacters(in: .whitespaces)
        guard !trimmedName.isEmpty else { return nil }

        // Only a cleanable row's size is an amount Mole would remove; an info row's size is
        // just a fact about something it noticed.
        let size = lastSize(in: rest)?.bytes ?? 0
        return MoleItem(
            name: trimmedName, size: size, kind: kind, detail: cleanedDetail(rest))
    }

    private static let drySizePattern = try! NSRegularExpression(
        pattern: ",?\\s*[0-9]+(?:\\.[0-9]+)?\\s*(?:TB|GB|MB|KB|B)\\+?\\s*dry$")

    /// The words after the name, minus the size the row already shows in its own column.
    private static func cleanedDetail(_ rest: String) -> String? {
        var detail = rest.trimmingCharacters(in: CharacterSet(charactersIn: " ,·"))
        let range = NSRange(detail.startIndex..<detail.endIndex, in: detail)
        detail = drySizePattern.stringByReplacingMatches(
            in: detail, options: [], range: range, withTemplate: "")
        detail = detail.trimmingCharacters(in: CharacterSet(charactersIn: " ,·"))
        if detail.hasPrefix("would free") || detail == "dry" { return nil }
        // An info row whose only detail is its size ("OrbStack data · 13.42GB").
        if let only = firstSize(in: detail), bytes(from: detail) == only.bytes,
            detail.allSatisfy({ $0.isNumber || $0 == "." || $0.isLetter || $0 == "+" }),
            !detail.contains(" ")
        {
            return nil
        }
        detail = detail.replacingOccurrences(of: " · ", with: " — ")
        return detail.isEmpty ? nil : detail
    }

    // MARK: - Summaries

    /// The run's headline figure, from whichever wording this command and version uses.
    public static func summary(in output: String) -> MoleSummary? {
        // "Removed:" and "Estimated space freed:" are 1.72's real-run lines for Clean and
        // Purge; a "Removed: Partially measured" with no size is passed over.
        let prefixes = [
            "Potential space:", "Would free approximately:", "Removed:", "Estimated space freed:",
            "Space freed:", "Freed:", "Total freed:", "Total:",
        ]
        for rawLine in output.split(separator: "\n").reversed() {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            guard let prefix = prefixes.first(where: { line.hasPrefix($0) }) else { continue }
            let rest = String(line.dropFirst(prefix.count))
            guard let size = firstSize(in: rest) else { continue }
            return MoleSummary(
                bytes: size.bytes, itemCount: itemCount(in: rest), isLowerBound: size.isLowerBound)
        }
        return nil
    }

    private static func itemCount(in text: String) -> Int? {
        let range = NSRange(text.startIndex..<text.endIndex, in: text)
        if let match = countPattern.firstMatch(in: text, range: range),
            let numberRange = Range(match.range(at: 1), in: text)
        {
            return Int(text[numberRange].replacingOccurrences(of: ",", with: ""))
        }
        // Purge: "| Items: 52 |"
        if let label = text.range(of: "Items:") {
            let digits = text[label.upperBound...].drop { $0 == " " }.prefix { $0.isNumber }
            return Int(digits)
        }
        return nil
    }

    /// Notes worth surfacing before a run, in Mole's own terms.
    public static func notes(in output: String) -> [MoleNote] {
        var notes: [MoleNote] = []
        let lowered = output.lowercased()
        if lowered.contains("system caches need sudo")
            || lowered.contains("system-level cleanup skipped")
        {
            notes.append(.adminStepsSkipped)
        }
        for rawLine in output.split(separator: "\n") {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            guard let first = line.first, itemKind(for: first) == .cleanable else { continue }
            let body = line.dropFirst().trimmingCharacters(in: .whitespaces)
            guard body.hasPrefix("Trash"), body.contains("empty") else { continue }
            let range = NSRange(body.startIndex..<body.endIndex, in: body)
            var count: Int?
            if let match = countPattern.firstMatch(in: body, range: range),
                let numberRange = Range(match.range(at: 1), in: body)
            {
                count = Int(body[numberRange].replacingOccurrences(of: ",", with: ""))
            }
            notes.append(.emptiesTrash(items: count))
            break
        }
        return notes
    }

    // MARK: - Purge

    /// `✓ [DRY RUN] ~/Projects/app/node_modules, 613.7MB` — one candidate per line.
    public static func purgeCandidates(in output: String, home: String = NSHomeDirectory())
        -> [MolePathEntry]
    {
        var entries: [MolePathEntry] = []
        for rawLine in output.split(separator: "\n") {
            var line = rawLine.trimmingCharacters(in: .whitespaces)
            guard let first = line.first, first == "✓" || first == "○" else { continue }
            line = line.dropFirst().trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("[DRY RUN]") {
                line = line.dropFirst("[DRY RUN]".count).trimmingCharacters(in: .whitespaces)
            }
            guard line.hasPrefix("~") || line.hasPrefix("/") else { continue }
            var path = line
            var size: UInt64?
            // Mole prints `<path>, <size>`, or `<path>, unknown` when sizing timed out
            // (project.sh). The suffix must be stripped in both cases: left on, the path no
            // longer names the folder, and Protect would write an entry that protects
            // nothing while the real folder is still deleted.
            if let comma = line.range(of: ", ", options: .backwards) {
                let suffix = line[comma.upperBound...].trimmingCharacters(in: .whitespaces)
                if suffix == "unknown" {
                    path = String(line[..<comma.lowerBound])
                } else if let parsed = firstSize(in: suffix) {
                    path = String(line[..<comma.lowerBound])
                    size = parsed.bytes
                }
            }
            entries.append(
                MolePathEntry(
                    section: "Project artifacts", path: expandTilde(path, home: home), size: size))
        }
        return entries
    }

    // MARK: - Uninstall plan

    /// The plan `uninstall --dry-run` prints, one entry per path, filed by what happens to it.
    ///
    ///     Files to be removed:
    ///     ◎ FreeScaler , 102.2MB
    ///       ✓ /Applications/FreeScaler.app , 102.2MB
    ///       ◎ System: /Library/LaunchDaemons/it.murus.helper.plist
    ///       ◎ Review only: /private/var/db/receipts/it.murus.FreeScaler.bom , 45KB
    ///
    ///     Personal data kept:
    ///       ⊙ ~/Library/Containers/it.murus.FreeScaler
    ///
    /// `✓` rows are removed, `System:` rows are removed with an administrator password, and
    /// `Review only:` rows are left alone. Rows under "Files to be removed" carry the app
    /// named by the header above them. A row in a shape Disker doesn't know is skipped, and
    /// so never removed.
    public static func uninstallPlan(in output: String, home: String = NSHomeDirectory())
        -> [MolePathEntry]
    {
        typealias Section = MolePreview.UninstallSection
        var entries: [MolePathEntry] = []
        var heading: String?
        var app: String?
        for rawLine in output.split(separator: "\n") {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            if line.hasSuffix(":"), !line.hasPrefix("/"), !line.hasPrefix("~"),
                let first = line.first, first.isLetter
            {
                heading = String(line.dropLast())
                app = nil
                continue
            }
            guard let heading, let first = line.first,
                first == "✓" || first == "⊙" || first == "○" || first == "◎"
            else { continue }
            var body = line.dropFirst().trimmingCharacters(in: .whitespaces)
            var size: UInt64?
            if let comma = body.range(of: " , ", options: .backwards) {
                size = firstSize(in: String(body[comma.upperBound...]))?.bytes
                body = String(body[..<comma.lowerBound])
            }
            let removing = heading.lowercased().contains("to be removed")
            // The per-app header ("◎ Slack [Brew] , 109.6MB") names the app, not a path.
            if removing, first == "◎", !body.hasPrefix("/"), !body.hasPrefix("~"),
                !body.hasPrefix("System:"), !body.hasPrefix("Review only:")
            {
                app = body.replacingOccurrences(of: " [Brew]", with: "")
                    .trimmingCharacters(in: .whitespaces)
                continue
            }
            let section: String
            if removing {
                if first == "✓" {
                    section = Section.removed
                } else if first == "◎", body.hasPrefix("System:") {
                    section = Section.system
                    body = body.dropFirst("System:".count).trimmingCharacters(in: .whitespaces)
                } else if first == "◎", body.hasPrefix("Review only:") {
                    section = Section.reviewOnly
                    body = body.dropFirst("Review only:".count).trimmingCharacters(in: .whitespaces)
                } else {
                    continue
                }
            } else if heading.lowercased().contains("kept") {
                section = Section.kept
            } else {
                // "Personal data to remove" only appears when Mole is asked to include it,
                // which Disker never does. Anything else unknown is not acted on either.
                continue
            }
            guard body.hasPrefix("/") || body.hasPrefix("~") else { continue }
            entries.append(
                MolePathEntry(
                    section: section, path: expandTilde(body, home: home), size: size,
                    group: removing ? app : nil))
        }
        return entries
    }

    /// Why Mole would not plan an uninstall, in its own words, e.g. "Malwarebytes requires
    /// the official Malwarebytes uninstaller". Nil when it gave no such reason.
    public static func uninstallRefusal(in output: String) -> String? {
        output.split(separator: "\n")
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .first { $0.contains("requires the official") && $0.contains("uninstaller") }
            .map { line in
                var text = line
                if let first = text.first, itemKind(for: first) != nil || first == "◎" {
                    text = text.dropFirst().trimmingCharacters(in: .whitespaces)
                }
                return text
            }
    }

    // MARK: - Optimize summary

    /// The lines of Optimize's closing banner, e.g. "Applied 5 optimizations" and
    /// "10 unchanged | 2 skipped". Empty when there is no banner.
    public static func optimizeSummary(in output: String) -> [String] {
        let lines = output.split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }
        let rules = lines.indices.filter { lines[$0].count >= 10 && lines[$0].allSatisfy { $0 == "=" } }
        guard rules.count >= 2 else { return [] }
        let body = lines[(rules[rules.count - 2] + 1)..<rules[rules.count - 1]]
        return body.filter { !$0.isEmpty }
    }

    // MARK: - Sizes

    struct ParsedSize {
        let bytes: UInt64
        let isLowerBound: Bool
    }

    static func firstSize(in text: String) -> ParsedSize? {
        sizes(in: text).first
    }

    static func lastSize(in text: String) -> ParsedSize? {
        sizes(in: text).last
    }

    private static func sizes(in text: String) -> [ParsedSize] {
        let range = NSRange(text.startIndex..<text.endIndex, in: text)
        return sizePattern.matches(in: text, options: [], range: range).compactMap { match in
            guard let valueRange = Range(match.range(at: 1), in: text),
                let unitRange = Range(match.range(at: 2), in: text),
                let value = Double(text[valueRange])
            else { return nil }
            return ParsedSize(
                bytes: bytes(value: value, unit: String(text[unitRange])),
                isLowerBound: match.range(at: 3).location != NSNotFound)
        }
    }

    /// Parses one size token such as "58.2MB" or "0B".
    public static func bytes(from token: String) -> UInt64? {
        firstSize(in: token)?.bytes
    }

    /// Mole reports decimal units (913.6MB), matching Finder, so 1 KB is 1000 bytes here.
    static func bytes(value: Double, unit: String) -> UInt64 {
        let multiplier: Double
        switch unit.uppercased() {
        case "TB": multiplier = 1_000_000_000_000
        case "GB": multiplier = 1_000_000_000
        case "MB": multiplier = 1_000_000
        case "KB": multiplier = 1_000
        default: multiplier = 1
        }
        return UInt64((value * multiplier).rounded())
    }

    static func expandTilde(_ path: String, home: String) -> String {
        if path == "~" { return home }
        if path.hasPrefix("~/") { return home + path.dropFirst() }
        return path
    }
}

/// Reads `~/.config/mole/clean-list.txt`, the per-path list `mole clean --dry-run` writes.
///
/// It is the stable half of the preview: plain paths and sizes under `=== Section ===`
/// headers, with no symbols to drift between versions.
///
///     === User essentials ===
///     /Users/me/Library/Caches/Homebrew  # 43.4MB
///     /Users/me/Library/Caches/GeoServices/Resources  # 52.1MB, counted under /Users/me/…
public enum MoleCleanList {

    public static var defaultURL: URL {
        URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent(".config/mole/clean-list.txt")
    }

    /// The time in the header line, which says whether this file came from the preview just
    /// run or from an older one.
    public static func generatedAt(_ text: String) -> Date? {
        guard let line = text.split(separator: "\n").first(where: { $0.contains("Cleanup Preview") }),
            let dash = line.range(of: " - ", options: .backwards)
        else { return nil }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd HH:mm:ss"
        return formatter.date(from: String(line[dash.upperBound...]).trimmingCharacters(in: .whitespaces))
    }

    /// Whether a list read after a preview that started at `startedAt` was written by that
    /// preview. The header's time decides when there is one; otherwise the file's own
    /// modification time must be no earlier than the preview's start. With neither, it is
    /// treated as left over from an earlier run, never as today's plan.
    public static func isCurrent(_ text: String, modified: Date?, startedAt: Date) -> Bool {
        // The header has whole seconds in local time, hence the small allowance.
        if let generated = generatedAt(text) { return generated >= startedAt.addingTimeInterval(-2) }
        guard let modified else { return false }
        return modified >= startedAt.addingTimeInterval(-1)
    }

    public static func parse(_ text: String) -> [MolePathEntry] {
        var entries: [MolePathEntry] = []
        var section: String?
        for rawLine in text.split(separator: "\n") {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("#") || line.isEmpty { continue }
            if line.hasPrefix("==="), line.hasSuffix("===") {
                section = line.trimmingCharacters(in: CharacterSet(charactersIn: "= "))
                continue
            }
            guard let section, line.hasPrefix("/") || line.hasPrefix("~") else { continue }

            guard let marker = line.range(of: "  # ", options: .backwards)
                ?? line.range(of: " # ", options: .backwards)
            else {
                entries.append(MolePathEntry(section: section, path: line, size: nil))
                continue
            }
            let path = String(line[..<marker.lowerBound]).trimmingCharacters(in: .whitespaces)
            let annotation = String(line[marker.upperBound...])
            var coveredBy: String?
            if let covered = annotation.range(of: "counted under ") {
                coveredBy = String(annotation[covered.upperBound...]).trimmingCharacters(in: .whitespaces)
            }
            let sizeToken = annotation.split(separator: ",").first.map(String.init) ?? annotation
            entries.append(
                MolePathEntry(
                    section: section, path: path,
                    size: MoleOutputParser.bytes(from: sizeToken),
                    coveredBy: coveredBy))
        }
        return entries
    }
}

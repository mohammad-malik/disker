import Foundation
import Testing

@testable import DiskerCore

/// Fixtures are real Mole output, trimmed and with the home folder renamed. 1.72.0's was
/// captured from `mole clean --dry-run < /dev/null` — the way Disker runs it — and 1.43.1's
/// is the grammar the original parser was written against.
enum MoleFixtures {

    static let clean143 = """
        Clean Your Mac

        ➤ User essentials
          → User app cache 111 items, 913.6MB dry
          → Darwin user temp files, 142 old items, 0B dry
          → Apple Python cache 5.1MB dry

        ➤ Developer tools
          → npm cache 12 items, 1.2GB dry
        """

    static let clean172 = """

        Clean Your Mac

        Dry Run Mode, Preview only, no deletions

        ◎ System caches need sudo, run sudo -v && mo clean --dry-run for full preview

        ⚙ Apple Silicon | Free space: 30.65GB
        ⚙ Whitelist: 22 core + 4 custom patterns active

        ➤ User essentials
          ○ User app cache · 11 items, 638.3MB dry
          ○ User app logs · 6 items, 750KB dry
          ○ Trash · would empty, 14 items

        ➤ App caches
          ○ macOS Help system cache · 5 items, 27.3MB dry
          ○ Maps geo tile cache · 6 items, 52.8MB dry
          ○ Apple Python cache · 5.1MB dry

        ➤ Browsers
          ✓ Nothing to clean

        ➤ Developer tools
          ○ npm cache · would clean
          ○ npm cache directory · 3 items, 16.5MB dry
          ⊙ Rust toolchains · 2 · ~/.rustup/toolchains
          ⊙ OrbStack container data · 13.42GB
          ○ Homebrew cleanup · would free 76.1MB
            ripgrep 15.2.0 · 6.8MB
            /opt/homebrew/Library/Homebrew/vendor/portable-ruby/4.0.9 · 34.6MB
          ⊙ Homebrew unused dependencies · 4 formulae · remove with brew autoremove

        ➤ App leftovers
          ◎ Stale login item · ~/Library/LaunchAgents/Example.plist · Missing app/helper target: /Applications/Example.app/Contents/MacOS/Example · review before removing

        ➤ Large files
          ⊙ Mail data · 1.40GB · ~/Library/Mail

        ➤ Project artifacts
          ⊙ Build artifacts · 19+ dirs, 200.0MB+ · mo purge


        ======================================================================
        Dry run complete - no changes made
        Potential space: 1.03GB · 84 items
        Detailed file list: /Users/alex/.config/mole/clean-list.txt
        ======================================================================
        """

    static let cleanList172 = """
        # Mole Cleanup Preview - 2026-12-21 07:39:06
        #
        # How to protect files:
        # 1. Run mo clean --whitelist and press Enter to save your selections
        # 2. Append paths below to ~/.config/mole/whitelist, one per line
        #


        === User essentials ===
        /Users/alex/Library/Caches/GeoServices  # 52.8MB
        /Users/alex/Library/Caches/Homebrew  # 43.4MB
        /Users/alex/Library/Logs/Baseband  # 0B
        /Users/alex/Library/Application Support/Some App/Cache  # 1.2MB

        === App caches ===
        /Users/alex/Library/Caches/com.apple.helpd/Generated  # 26.0MB
        /Users/alex/Library/Caches/GeoServices/Resources  # 52.1MB, counted under /Users/alex/Library/Caches/GeoServices

        === Developer tools ===
        /Users/alex/.npm/_cacache/content-v2  # 16.5MB
        """

    static let purge172 = """
        ✓ [DRY RUN] ~/Projects/web/node_modules, 613.7MB
        ✓ [DRY RUN] ~/Projects/web/.next, 926KB
        ✓ [DRY RUN] ~/Projects/My App/build, 567.4MB


        ======================================================================
        Dry run complete - no changes made
        Would free approximately: 1.18GB | Items: 3 | Free: 30.65GB
        ======================================================================
        """

    static let installer172 = """
        ○ DRY RUN MODE, No installer files will be removed


        Select Installers to Remove [1/21] , 0B, 0 selected

        ➤ ○ Alcove 1.0.3 XMac App.dmg                  12.2MB | Downloads
          ○ BetterDisplay-v4.3.4.dmg                   23.6MB | Downloads
          ○ Keyboard Clean Tool.zip                     624KB | Downloads

        ↑↓  |  Space Select  |  Enter Confirm  |  A All  |  I Invert  |  Q Quit
        """

    static let optimize172 = """
        ➤ Network Cache Refresh
          ○ DNS cache refreshed

        ➤ Launch Agents Cleanup
          ◎ Launch Agent Example: program missing at /Applications/Example.app/Contents/MacOS/Example

        ======================================================================
        Dry Run Complete, No Changes Made
        Would apply 5 optimizations
        ======================================================================
        """

    static let uninstallPlan172 = """
        ○ DRY RUN MODE, No app files or settings will be modified

        ◎ Matched 1 app(s):
        1. DB Browser for SQLite  109.6MB  |  Last: 2y ago


        Files to be removed:
        ◎ DB Browser for SQLite [Brew] , 109.6MB
          ✓ /Applications/DB Browser for SQLite.app , 109.6MB

        Personal data kept:
          ⊙ ~/Library/Preferences/net.sourceforge.sqlitebrowser.plist

        D choose personal data

        Dry run complete; the list above is the plan and no apps were removed.
        """

    static let appList172 = """
        [
          {"name": "Parallels Desktop", "bundle_id": "com.parallels.desktop.console", "source": "App", "uninstall_name": "Parallels Desktop", "path": "/Applications/Parallels Desktop.app", "size": "651.0MB"},
          {"name": "DB Browser for SQLite", "bundle_id": "net.sourceforge.sqlitebrowser", "source": "Homebrew", "uninstall_name": "db-browser-for-sqlite", "path": "/Applications/DB Browser for SQLite.app", "size": "109.6MB"},
          {"name": "Tiny", "bundle_id": "com.example.tiny", "source": "App", "uninstall_name": "Tiny", "path": "/Applications/Tiny.app", "size": "--"}
        ]
        """

    static let history172 = """
        {
          "logs": {"operations": "/Users/alex/Library/Logs/mole/operations.log"},
          "limit": 2,
          "sessions": [
            {"command": "clean", "run_id": "20261221060205-1", "attribution": "run", "started_at": "2026-12-21 06:02:05", "ended_at": "2026-12-21 06:03:58", "items": 263, "size": "4.57GB", "operation_count": 300, "failed_tasks": 0, "actions": {"removed": 263, "trashed": 0, "skipped": 37, "failed": 0, "rebuilt": 0, "other": 0}},
            {"command": "clean-dry-run", "run_id": "20261221073833-2", "attribution": "run", "started_at": "2026-12-21 07:38:33", "ended_at": "", "items": 0, "size": "0B", "operation_count": 104, "failed_tasks": 0, "actions": {"removed": 0, "trashed": 0, "skipped": 104, "failed": 0, "rebuilt": 0, "other": 0}}
          ],
          "deletions": []
        }
        """

    static let operationsLog172 = """
        # ========== clean run=20261221060205-1 session started at 2026-12-21 06:02:05 ==========
        [2026-12-21 06:03:38] [clean run=20261221060205-1] REMOVED /Users/alex/Library/Caches/A Folder (3.4MB)
        [2026-12-21 06:03:38] [clean run=20261221060205-1] REMOVED /Users/alex/Library/Caches/b (8KB)
        [2026-12-21 06:03:39] [clean-dry-run run=20261221060205-9] SKIPPED /Users/alex/Library/Caches/c (protected)
        [2026-12-21 06:03:40] [clean run=20261221060205-1] SKIPPED /Users/alex/Library/Caches/d (protected)
        [2026-12-21 06:03:41] [clean run=20261221060205-1] FAILED /Users/alex/Library/Caches/e (permission denied)
        # ========== clean run=20261221060205-1 session ended at 2026-12-21 06:03:58, 263 items, 4.57GB ==========
        """
}

@Suite("Mole output parsing")
struct MoleParserTests {

    @Test("1.43.1 sections and arrow items still parse")
    func clean143() throws {
        let categories = MoleOutputParser.categories(in: MoleFixtures.clean143)
        #expect(categories.map(\.name) == ["User essentials", "Developer tools"])
        let essentials = try #require(categories.first)
        #expect(essentials.items.map(\.name) == ["User app cache", "Darwin user temp files", "Apple Python cache"])
        #expect(essentials.items[0].size == 913_600_000)
        #expect(essentials.items[0].detail == "111 items")
        #expect(essentials.items.allSatisfy { $0.kind == .cleanable })

        let report = MoleOutputParser.parse(MoleFixtures.clean143)
        #expect(report.totalReclaimable == 913_600_000 + 5_100_000 + 1_200_000_000)
    }

    @Test("1.72.0 sections, the three row kinds, and the · separator")
    func clean172() throws {
        let categories = MoleOutputParser.categories(in: MoleFixtures.clean172)
        #expect(
            categories.map(\.name)
                == ["User essentials", "App caches", "Developer tools", "App leftovers", "Large files",
                    "Project artifacts"])
        // "Browsers" said "Nothing to clean" and is dropped rather than shown empty.
        #expect(!categories.contains { $0.name == "Browsers" })

        let essentials = try #require(categories.first)
        #expect(essentials.items[0].name == "User app cache")
        #expect(essentials.items[0].size == 638_300_000)
        #expect(essentials.items[0].detail == "11 items")
        #expect(essentials.items[2].name == "Trash")
        #expect(essentials.items[2].size == 0)

        let developer = try #require(categories.first { $0.name == "Developer tools" })
        let orbStack = try #require(developer.items.first { $0.name == "OrbStack container data" })
        #expect(orbStack.kind == .info)
        let brew = try #require(developer.items.first { $0.name == "Homebrew cleanup" })
        #expect(brew.kind == .cleanable)
        #expect(brew.size == 76_100_000)
        // Continuation lines under Homebrew are detail, not rows of their own.
        #expect(!developer.items.contains { $0.name.hasPrefix("ripgrep") })

        let leftovers = try #require(categories.first { $0.name == "App leftovers" })
        #expect(leftovers.items.first?.kind == .review)

        // Info and review rows never reach a total: 13.42 GB of OrbStack data is a fact
        // Mole mentions, not something it would delete.
        #expect(developer.totalSize == 16_500_000 + 76_100_000)
    }

    @Test("The 1.72 summary line is the headline figure")
    func summary172() throws {
        let summary = try #require(MoleOutputParser.summary(in: MoleFixtures.clean172))
        #expect(summary.bytes == 1_030_000_000)
        #expect(summary.itemCount == 84)
        #expect(!summary.isLowerBound)
        #expect(MoleOutputParser.parse(MoleFixtures.clean172).totalReclaimable == 1_030_000_000)
    }

    @Test("Notes: admin steps skipped, and the Trash will be emptied")
    func notes172() {
        let notes = MoleOutputParser.notes(in: MoleFixtures.clean172)
        #expect(notes.contains(.adminStepsSkipped))
        #expect(notes.contains(.emptiesTrash(items: 14)))
        #expect(MoleOutputParser.notes(in: MoleFixtures.clean143).isEmpty)
    }

    @Test("Colour codes and carriage-return redraws are removed before parsing")
    func ansi() {
        let coloured =
            "\u{1B}[0;35m➤\u{1B}[0m User essentials\n  \u{1B}[0;32m○\u{1B}[0m Logs · 2 items, \u{1B}[1;33m1.5MB\u{1B}[0m dry\n"
            + "Scanning…\r\u{1B}[K  ○ Caches · 3.0MB dry\n"
        let plain = ANSIStripper.plainText(coloured)
        #expect(!plain.contains("\u{1B}"))
        let categories = MoleOutputParser.categories(in: plain)
        #expect(categories.first?.items.map(\.name) == ["Logs", "Caches"])
        #expect(categories.first?.totalSize == 4_500_000)
    }

    @Test("Output with no sections is unreadable, never zero bytes")
    func unreadable() {
        if case .parsed = MoleOutputParser.parse("Usage: mo clean [OPTIONS]\n") {
            Issue.record("Help text must not parse as an empty preview")
        }
        // The installer selector's highlighted row starts with the section arrow; it is an
        // item, so it must not open a section of its own.
        #expect(MoleOutputParser.categories(in: MoleFixtures.installer172).isEmpty)
    }

    @Test("clean-list.txt: sections, sizes, and rows counted under a parent")
    func cleanList() throws {
        let entries = MoleCleanList.parse(MoleFixtures.cleanList172)
        #expect(entries.count == 7)
        let geo = try #require(entries.first { $0.path.hasSuffix("Caches/GeoServices") })
        #expect(geo.section == "User essentials")
        #expect(geo.size == 52_800_000)
        #expect(geo.coveredBy == nil)
        let resources = try #require(entries.first { $0.path.hasSuffix("GeoServices/Resources") })
        #expect(resources.coveredBy == "/Users/alex/Library/Caches/GeoServices")
        #expect(resources.section == "App caches")
        // Paths with spaces survive.
        #expect(entries.contains { $0.path == "/Users/alex/Library/Application Support/Some App/Cache" })

        let generated = try #require(MoleCleanList.generatedAt(MoleFixtures.cleanList172))
        let parts = Calendar.current.dateComponents([.year, .month, .day, .hour], from: generated)
        #expect(parts.year == 2026 && parts.month == 12 && parts.day == 21 && parts.hour == 7)

        // Bytes already counted under a parent are not counted twice.
        let preview = MolePreview(
            operation: .clean, categories: [], paths: entries, summary: nil, notes: [], log: "")
        #expect(preview.reclaimableBytes == 52_800_000 + 43_400_000 + 1_200_000 + 26_000_000 + 16_500_000)
    }

    @Test("Purge candidates and the 'Would free approximately' summary")
    func purge() throws {
        let entries = MoleOutputParser.purgeCandidates(in: MoleFixtures.purge172, home: "/Users/alex")
        #expect(entries.map(\.path) == [
            "/Users/alex/Projects/web/node_modules", "/Users/alex/Projects/web/.next",
            "/Users/alex/Projects/My App/build",
        ])
        #expect(entries[0].size == 613_700_000)
        let summary = try #require(MoleOutputParser.summary(in: MoleFixtures.purge172))
        #expect(summary.bytes == 1_180_000_000)
        #expect(summary.itemCount == 3)
    }

    @Test("A purge row Mole could not size keeps its real path")
    func purgeUnknownSize() {
        let output = """
            ✓ [DRY RUN] ~/Projects/App/node_modules, unknown
            ✓ [DRY RUN] ~/Projects/Web/.next, 12.0MB
            """
        let entries = MoleOutputParser.purgeCandidates(in: output, home: "/Users/alex")
        #expect(entries.map(\.path) == [
            "/Users/alex/Projects/App/node_modules", "/Users/alex/Projects/Web/.next",
        ])
        #expect(entries[0].size == nil)
        #expect(entries[1].size != nil)
    }

    @Test("Installer selector rows, including the highlighted one")
    func installers() {
        let (entries, total) = MoleOutputParser.installerCandidates(in: MoleFixtures.installer172)
        #expect(entries.map(\.path) == [
            "Alcove 1.0.3 XMac App.dmg", "BetterDisplay-v4.3.4.dmg", "Keyboard Clean Tool.zip",
        ])
        #expect(entries.first?.section == "Downloads")
        #expect(entries.last?.size == 624_000)
        #expect(total == 21)
    }

    @Test("Optimize checklist")
    func optimize() {
        let categories = MoleOutputParser.categories(in: MoleFixtures.optimize172)
        #expect(categories.map(\.name) == ["Network Cache Refresh", "Launch Agents Cleanup"])
        #expect(categories[1].items.first?.kind == .review)
    }

    @Test("Uninstall plan keeps paths with spaces and separates kept data")
    func uninstallPlan() {
        let entries = MoleOutputParser.uninstallPlan(in: MoleFixtures.uninstallPlan172, home: "/Users/alex")
        #expect(entries.count == 2)
        #expect(entries[0].section == "Files to be removed")
        #expect(entries[0].path == "/Applications/DB Browser for SQLite.app")
        #expect(entries[0].size == 109_600_000)
        #expect(entries[1].section == "Personal data kept")
        #expect(entries[1].path == "/Users/alex/Library/Preferences/net.sourceforge.sqlitebrowser.plist")
    }

    @Test("uninstall --list JSON, with names containing spaces kept whole")
    func appList() throws {
        let apps = try #require(MoleApp.decodeList(MoleFixtures.appList172))
        #expect(apps.count == 3)
        #expect(apps[0].uninstallName == "Parallels Desktop")
        #expect(apps[0].size == 651_000_000)
        #expect(apps[1].isHomebrew)
        #expect(apps[1].uninstallName == "db-browser-for-sqlite")
        #expect(apps[2].size == nil)
        #expect(MoleApp.decodeList("No apps") == nil)
    }

    @Test("history --json: real runs are told apart from previews")
    func history() throws {
        let history = try #require(MoleHistory.decode(MoleFixtures.history172))
        #expect(history.sessions.count == 2)
        #expect(history.sessions[0].isRealRun)
        #expect(history.sessions[0].size == 4_570_000_000)
        #expect(!history.sessions[1].isRealRun)
    }
}

@Suite("Mole configuration")
struct MoleConfigurationTests {

    @Test("App names with spaces stay single arguments")
    func appNamesKeepSpaces() {
        var configuration = MoleConfiguration(operation: .uninstall)
        configuration.appNames = ["Parallels Desktop", "db-browser-for-sqlite"]
        #expect(configuration.previewArguments() == [
            "uninstall", "--dry-run", "Parallels Desktop", "db-browser-for-sqlite",
        ])
        #expect(configuration.runArguments() == nil)
        #expect(
            configuration.commandLine(arguments: configuration.terminalArguments())
                == "mo uninstall 'Parallels Desktop' db-browser-for-sqlite")
        #expect(MoleConfiguration.shellQuoted("it's") == "'it'\\''s'")
    }

    @Test("Only Clean and Purge run inside Disker, and Purge confirms with --yes")
    func runArguments() {
        #expect(MoleConfiguration(operation: .clean).runArguments() == ["clean"])
        #expect(MoleConfiguration(operation: .purge).runArguments() == ["purge", "--yes"])
        #expect(MoleConfiguration(operation: .optimize).runArguments() == nil)
        #expect(MoleConfiguration(operation: .installer).runArguments() == nil)
        #expect(MoleOperation.clean.deletesPermanently)
        #expect(!MoleOperation.uninstall.deletesPermanently)
    }
}

@Suite("Mole activity log")
struct MoleActivityLogTests {

    @Test("Removals, skips and the session total, for this command only")
    func tally() throws {
        var tally = MoleRunTally()
        tally.absorb(
            MoleFixtures.operationsLog172.split(separator: "\n").map(String.init), command: "clean")
        #expect(tally.removedCount == 2)
        #expect(tally.removedBytes == 3_408_000)
        #expect(tally.skippedCount == 1)
        #expect(tally.failedCount == 1)
        #expect(tally.lastPath == "/Users/alex/Library/Caches/b")
        let end = try #require(tally.sessionEnd)
        #expect(end.items == 263)
        #expect(end.bytes == 4_570_000_000)
    }

    @Test("Paths with spaces and parentheses-free notes")
    func event() throws {
        let event = try #require(
            MoleActivityLog.event(
                from: "[2026-12-21 06:03:38] [clean run=1] REMOVED /Users/alex/Library/Caches/A Folder (3.4MB)"))
        #expect(event.path == "/Users/alex/Library/Caches/A Folder")
        #expect(event.size == 3_400_000)
        #expect(event.action == .removed)
    }

    @Test("Reading only what was appended, and never half a line")
    func incrementalRead() throws {
        let directory = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("disker-molelog-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("operations.log")
        try "old line\n".write(to: url, atomically: true, encoding: .utf8)
        let log = MoleActivityLog(url: url)
        let start = log.endOffset()

        let handle = try FileHandle(forWritingTo: url)
        try handle.seekToEnd()
        try handle.write(contentsOf: Data("first\nsecond-partial".utf8))
        let (lines, next) = log.read(from: start)
        #expect(lines == ["first"])
        try handle.write(contentsOf: Data(" done\n".utf8))
        try handle.close()
        #expect(log.read(from: next).lines == ["second-partial done"])
    }
}

@Suite("Mole whitelist and purge paths")
struct MoleConfigFileTests {

    private func makeDirectory() throws -> URL {
        let directory = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("disker-moleconfig-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory
    }

    @Test("A new whitelist starts with Mole's defaults, so they are not silently dropped")
    func seedsDefaults() throws {
        let directory = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = MoleConfigFile(kind: .whitelist, directory: directory)
        #expect(try file.add("/Users/alex/Library/Caches/Keep Me"))
        let entries = try file.entries()
        #expect(entries.contains("~/.ollama/models/*"))
        #expect(entries.contains("FINDER_METADATA"))
        #expect(entries.last == "/Users/alex/Library/Caches/Keep Me")
    }

    @Test("Comments survive, duplicates are refused, and ~ matches the home folder")
    func editsPreserveComments() throws {
        let directory = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("whitelist")
        try "# Mine\n\n~/Library/Caches/Keep\n# trailing comment\n".write(
            to: url, atomically: true, encoding: .utf8)
        let file = MoleConfigFile(kind: .whitelist, directory: directory)

        #expect(try !file.add(NSHomeDirectory() + "/Library/Caches/Keep"))
        #expect(try file.add("/tmp/other"))
        #expect(MoleWhitelist(entries: try file.entries()).protects(NSHomeDirectory() + "/Library/Caches/Keep"))
        #expect(try file.remove("~/Library/Caches/Keep"))
        let text = try String(contentsOf: url, encoding: .utf8)
        #expect(text == "# Mine\n\n# trailing comment\n/tmp/other\n")
    }

    @Test("Glob entries protect what they match")
    func globs() throws {
        let directory = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        try "/Users/alex/Library/Caches/JetBrains*\n".write(
            to: directory.appendingPathComponent("whitelist"), atomically: true, encoding: .utf8)
        let matcher = MoleWhitelist(entries: try MoleConfigFile(kind: .whitelist, directory: directory).entries())
        #expect(matcher.protects("/Users/alex/Library/Caches/JetBrains2026"))
        #expect(!matcher.protects("/Users/alex/Library/Caches/Other"))
    }
}

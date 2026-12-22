import Darwin
import Foundation
import Testing

@testable import DiskerCore

/// A temporary `~/.config/mole` stand-in. Nothing here touches the real one.
private struct ConfigFolder {
    let url: URL

    init() throws {
        url = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("disker-mole-safety-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    }

    var whitelist: MoleConfigFile { MoleConfigFile(kind: .whitelist, directory: url) }
    var purgePaths: MoleConfigFile { MoleConfigFile(kind: .purgePaths, directory: url) }

    func write(_ text: String, to name: String = "whitelist") throws {
        try Data(text.utf8).write(to: url.appendingPathComponent(name))
    }

    func bytes(_ name: String = "whitelist") throws -> Data {
        try Data(contentsOf: url.appendingPathComponent(name))
    }

    func remove() { try? FileManager.default.removeItem(at: url) }
}

// MARK: - M1: a preview is bound to what runs

@Suite("Mole preview authorization")
struct MoleAuthorizationTests {

    private func authorize(
        _ folder: ConfigFolder, _ gate: inout MoleRunGate, _ configuration: MoleConfiguration,
        apps: [String] = []
    ) throws {
        let r1 = gate.beginPreview(configuration.operation)
        let ticket = try #require(r1)
        let authorization = try MoleAuthorization.capture(
            configuration: configuration, appPaths: apps, directory: folder.url,
            generation: ticket.generation)
        let r2 = gate.finishPreview(ticket, authorization: authorization, takenAt: Date())
        #expect(r2)
    }

    private func current(
        _ folder: ConfigFolder, _ gate: MoleRunGate, _ configuration: MoleConfiguration,
        apps: [String] = []
    ) throws -> MoleAuthorization {
        try MoleAuthorization.capture(
            configuration: configuration, appPaths: apps, directory: folder.url,
            generation: gate.generation)
    }

    /// The round-2 blocker: preview, unprotect, then confirm a dialog quoting the preview.
    @Test("Unprotecting a path after the preview refuses the run")
    func unprotectAfterPreview() throws {
        let folder = try ConfigFolder()
        defer { folder.remove() }
        try folder.write("~/.ollama/models/*\n")
        var gate = MoleRunGate()
        let clean = MoleConfiguration(operation: .clean)
        try authorize(folder, &gate, clean)
        #expect(gate.refusal(for: .clean, current: try current(folder, gate, clean)) == nil)

        #expect(try folder.whitelist.remove("~/.ollama/models/*"))
        let refusal = gate.refusal(for: .clean, current: try current(folder, gate, clean))
        #expect(refusal == .changed(.whitelist))
        let r3Now = try current(folder, gate, clean)
        let r3 = gate.beginRun(.clean, current: r3Now)
        #expect(r3 != nil)
        #expect(!gate.isRunning)
    }

    @Test("A change made outside Disker is noticed")
    func externalEdit() throws {
        let folder = try ConfigFolder()
        defer { folder.remove() }
        var gate = MoleRunGate()
        let purge = MoleConfiguration(operation: .purge)
        try authorize(folder, &gate, purge)
        try folder.write("~/Projects\n", to: "purge_paths")
        #expect(gate.refusal(for: .purge, current: try current(folder, gate, purge)) == .changed(.purgePaths))
    }

    @Test("Options and app selection are part of the authorization")
    func optionsAndApps() throws {
        let folder = try ConfigFolder()
        defer { folder.remove() }
        var gate = MoleRunGate()
        var purge = MoleConfiguration(operation: .purge)
        try authorize(folder, &gate, purge)
        purge.includeEmpty = true
        #expect(gate.refusal(for: .purge, current: try current(folder, gate, purge)) == .changed(.options))

        var uninstall = MoleConfiguration(operation: .uninstall)
        uninstall.appNames = ["Slack"]
        try authorize(folder, &gate, uninstall, apps: ["/Applications/Slack.app"])
        #expect(
            gate.refusal(for: .uninstall, current: try current(folder, gate, uninstall, apps: ["/Applications/Other.app"]))
                == .changed(.apps))
    }

    @Test("A settings change voids finished previews and the one in flight")
    func settingsChangeVoidsPreviews() throws {
        let folder = try ConfigFolder()
        defer { folder.remove() }
        var gate = MoleRunGate()
        let clean = MoleConfiguration(operation: .clean)
        try authorize(folder, &gate, clean)
        gate.settingsChanged()
        #expect(gate.refusal(for: .clean, current: try current(folder, gate, clean)) == .noPreview)

        let r4 = gate.beginPreview(.clean)
        let ticket = try #require(r4)
        let authorization = try MoleAuthorization.capture(
            configuration: clean, directory: folder.url, generation: ticket.generation)
        gate.settingsChanged()
        let accepted = gate.finishPreview(ticket, authorization: authorization, takenAt: Date())
        #expect(!accepted)
        #expect(gate.authorized[.clean] == nil)
    }

    @Test("Protecting a listed row keeps only that preview, re-stamped with the new file")
    func protectKeepsListedPreview() throws {
        let folder = try ConfigFolder()
        defer { folder.remove() }
        var gate = MoleRunGate()
        let clean = MoleConfiguration(operation: .clean)
        let purge = MoleConfiguration(operation: .purge)
        try authorize(folder, &gate, purge)
        try authorize(folder, &gate, clean)

        try folder.whitelist.add("~/Library/Caches/Listed")
        let refreshed = try current(folder, gate, clean)
        gate.settingsChanged(keeping: .clean, refreshed: refreshed)
        #expect(gate.refusal(for: .clean, current: try current(folder, gate, clean)) == nil)
        #expect(gate.refusal(for: .purge, current: try current(folder, gate, purge)) == .noPreview)
    }

    @Test("An old preview and a spent one both refuse")
    func expiryAndOneRunPerPreview() throws {
        let folder = try ConfigFolder()
        defer { folder.remove() }
        var gate = MoleRunGate()
        let clean = MoleConfiguration(operation: .clean)
        try authorize(folder, &gate, clean)
        let later = Date().addingTimeInterval(MoleRunGate.previewValidity + 1)
        #expect(gate.refusal(for: .clean, current: try current(folder, gate, clean), now: later) == .expired)

        let r5Now = try current(folder, gate, clean)

        let r5 = gate.beginRun(.clean, current: r5Now)
        #expect(r5 == nil)
        gate.endRun()
        let r6Now = try current(folder, gate, clean)
        let r6 = gate.beginRun(.clean, current: r6Now)
        #expect(r6 == .noPreview)

        try authorize(folder, &gate, clean)
        let r7Now = try current(folder, gate, clean)
        let r7 = gate.authorizeHandoff(.clean, current: r7Now)
        #expect(r7 == nil)
        let r8Now = try current(folder, gate, clean)
        let r8 = gate.authorizeHandoff(.clean, current: r8Now)
        #expect(r8 == .noPreview)
    }

    @Test("An unreadable settings file cannot authorize anything")
    func unreadableCannotAuthorize() throws {
        let folder = try ConfigFolder()
        defer { folder.remove() }
        try FileManager.default.createDirectory(
            at: folder.url.appendingPathComponent("whitelist"), withIntermediateDirectories: true)
        #expect(throws: MoleConfigFile.FileError.self) {
            try MoleAuthorization.capture(
                configuration: MoleConfiguration(operation: .clean), directory: folder.url, generation: 0)
        }
    }
}

// MARK: - M2: one preview at a time

@Suite("One Mole preview at a time")
struct MoleRunGateTests {

    @Test("A second preview, of any tool, waits for the first")
    func singlePreview() throws {
        var gate = MoleRunGate()
        let r9 = gate.beginPreview(.clean)
        #expect(r9 != nil)
        let r10 = gate.beginPreview(.purge)
        #expect(r10 == nil)
        let r11 = gate.beginPreview(.clean)
        #expect(r11 == nil)
    }

    @Test("No real run while any preview is in flight")
    func noRunDuringPreview() throws {
        var gate = MoleRunGate()
        let purge = MoleConfiguration(operation: .purge)
        let authorization = MoleAuthorization(
            configuration: purge, appPaths: [], whitelist: .missing, purgePaths: .missing, generation: 0)
        let r12 = gate.beginPreview(.purge)
        let first = try #require(r12)
        let r13 = gate.finishPreview(first, authorization: authorization, takenAt: Date())
        #expect(r13)
        let r14 = gate.beginPreview(.clean)
        _ = try #require(r14)
        let r15 = gate.beginRun(.purge, current: authorization)
        #expect(r15 == .previewInProgress)
        #expect(!gate.isRunning)
    }

    @Test("A stopped preview's result is dropped, and never replaces a newer one")
    func stoppedResultDropped() throws {
        var gate = MoleRunGate()
        let r16 = gate.beginPreview(.clean)
        let stale = try #require(r16)
        gate.cancelPreview()
        let r17 = gate.beginPreview(.purge)
        let fresh = try #require(r17)
        let authorization = MoleAuthorization(
            configuration: MoleConfiguration(operation: .clean), appPaths: [],
            whitelist: .missing, purgePaths: .missing, generation: 0)
        let accepted = gate.finishPreview(stale, authorization: authorization, takenAt: Date())
        #expect(!accepted)
        #expect(gate.activePreview == fresh)
        #expect(gate.authorized[.clean] == nil)
    }

    @Test("No preview starts while a run is going")
    func noPreviewDuringRun() throws {
        var gate = MoleRunGate()
        let clean = MoleConfiguration(operation: .clean)
        let authorization = MoleAuthorization(
            configuration: clean, appPaths: [], whitelist: .missing, purgePaths: .missing, generation: 0)
        let r18 = gate.beginPreview(.clean)
        let ticket = try #require(r18)
        let r19 = gate.finishPreview(ticket, authorization: authorization, takenAt: Date())
        #expect(r19)
        let r20 = gate.beginRun(.clean, current: authorization)
        #expect(r20 == nil)
        let r21 = gate.beginPreview(.purge)
        #expect(r21 == nil)
        gate.endRun()
        let r22 = gate.beginPreview(.purge)
        #expect(r22 != nil)
    }
}

// MARK: - M4: the whitelist file

@Suite("Mole whitelist file safety", .serialized)
struct MoleWhitelistFileTests {

    @Test("A missing file is Mole's defaults; nothing else is")
    func missingIsDefaults() throws {
        let folder = try ConfigFolder()
        defer { folder.remove() }
        let contents = try folder.whitelist.read()
        #expect(!contents.exists)
        #expect(contents.fingerprint == .missing)
        let defaults = MoleWhitelist(entries: nil, home: "/Users/alex")
        #expect(defaults.protects("/Users/alex/.ollama/models/llama"))
    }

    @Test("An unreadable file throws, and an edit leaves it untouched")
    func unreadable() throws {
        let folder = try ConfigFolder()
        defer { folder.remove() }
        try folder.write("~/Library/Caches/Keep\n")
        let path = folder.url.appendingPathComponent("whitelist").path
        chmod(path, 0o000)
        defer { chmod(path, 0o644) }
        guard access(path, R_OK) != 0 else { return }  // running as root: nothing to test

        #expect(throws: MoleConfigFile.FileError.self) { try folder.whitelist.entries() }
        #expect(throws: MoleConfigFile.FileError.self) { try folder.whitelist.add("~/Library/Caches/New") }
        #expect(throws: MoleConfigFile.FileError.self) { try folder.whitelist.remove("~/Library/Caches/Keep") }
        chmod(path, 0o644)
        #expect(try String(contentsOfFile: path, encoding: .utf8) == "~/Library/Caches/Keep\n")
    }

    @Test("A file that isn't UTF-8 throws, and is never rewritten")
    func malformed() throws {
        let folder = try ConfigFolder()
        defer { folder.remove() }
        let original = Data("~/Keep\n".utf8) + Data([0xFF, 0xFE, 0x0A])
        try original.write(to: folder.url.appendingPathComponent("whitelist"))
        #expect(throws: MoleConfigFile.FileError.undecodable(path: folder.whitelist.url.path)) {
            try folder.whitelist.entries()
        }
        #expect(throws: MoleConfigFile.FileError.self) { try folder.whitelist.add("~/Library/Caches/New") }
        #expect(try folder.bytes() == original)
    }

    @Test("A link to a file is read and written through; a broken link is refused")
    func symlinked() throws {
        let folder = try ConfigFolder()
        defer { folder.remove() }
        let target = folder.url.appendingPathComponent("dotfiles-whitelist")
        try Data("~/Library/Caches/Keep\n".utf8).write(to: target)
        let link = folder.url.appendingPathComponent("whitelist")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: target)

        #expect(try folder.whitelist.entries() == ["~/Library/Caches/Keep"])
        #expect(try folder.whitelist.add("~/Library/Caches/New"))
        let attributes = try FileManager.default.attributesOfItem(atPath: link.path)
        #expect(attributes[.type] as? FileAttributeType == .typeSymbolicLink)
        #expect(try String(contentsOf: target, encoding: .utf8) == "~/Library/Caches/Keep\n~/Library/Caches/New\n")

        try FileManager.default.removeItem(at: target)
        #expect(throws: MoleConfigFile.FileError.notAFile(path: link.path)) { try folder.whitelist.read() }
        #expect(throws: MoleConfigFile.FileError.self) { try folder.whitelist.add("~/Library/Caches/Other") }
        #expect(!FileManager.default.fileExists(atPath: target.path))
    }

    @Test("A folder where the file should be is refused, not treated as empty")
    func directoryInstead() throws {
        let folder = try ConfigFolder()
        defer { folder.remove() }
        try FileManager.default.createDirectory(
            at: folder.url.appendingPathComponent("whitelist"), withIntermediateDirectories: true)
        #expect(throws: MoleConfigFile.FileError.self) { try folder.whitelist.entries() }
        #expect(throws: MoleConfigFile.FileError.self) { try folder.whitelist.add("~/Library/Caches/New") }
    }

    @Test("A file changed during an edit is left with the other writer's change")
    func concurrentlyModified() throws {
        let folder = try ConfigFolder()
        defer { folder.remove() }
        try folder.write("~/Library/Caches/Keep\n")
        let url = folder.url.appendingPathComponent("whitelist")
        var file = folder.whitelist
        file.beforeWrite = {
            try? Data("~/Library/Caches/Keep\n~/Written/Elsewhere\n".utf8).write(to: url)
        }
        #expect(throws: MoleConfigFile.FileError.changedDuringEdit(path: url.path)) {
            try file.add("~/Library/Caches/Mine")
        }
        #expect(try folder.whitelist.entries() == ["~/Library/Caches/Keep", "~/Written/Elsewhere"])
    }

    @Test("Entries Mole rejects are refused when added, and ignored when read")
    func validation() throws {
        let folder = try ConfigFolder()
        defer { folder.remove() }
        for bad in [
            "../etc", "~/a/../b", "relative/path", "-rf", "/a//b", "/System/Library", "/etc",
            "/Users/alex/a\u{07}b", "",
        ] {
            #expect(throws: MoleConfigFile.FileError.self, "\(bad.debugDescription)") {
                try folder.whitelist.add(bad)
            }
        }
        #expect(!FileManager.default.fileExists(atPath: folder.whitelist.url.path))

        #expect(MoleConfigFile.problem(with: "~/ok", kind: .whitelist) == nil)
        #expect(MoleConfigFile.problem(with: "$HOME/ok", kind: .whitelist) == nil)
        #expect(MoleConfigFile.problem(with: "FINDER_METADATA", kind: .whitelist) == nil)
        #expect(MoleConfigFile.problem(with: "-delete", kind: .purgePaths) != nil)
        #expect(MoleConfigFile.problem(with: "Projects", kind: .purgePaths) != nil)
        #expect(MoleConfigFile.problem(with: "~/Projects", kind: .purgePaths) == nil)

        let matcher = MoleWhitelist(
            entries: ["relative", "/a/../b", "~/ok", "/a//b", "/System/x"], home: "/Users/alex")
        #expect(matcher.patterns == ["/Users/alex/ok"])
        #expect(matcher.rejected.count == 4)
        #expect(!matcher.protects("/a/b"))
    }

    /// The rules of `is_path_whitelisted` in Mole 1.72.
    @Test("The matcher applies Mole's rules")
    func matcher() {
        let home = "/Users/alex"
        let matcher = MoleWhitelist(
            entries: [
                "~/Library/Caches/JetBrains*", "/data/exact", "~/.ollama/models/*", "~/Logs/*.log",
                "$HOME/Library/Caches/com.example", "FINDER_METADATA",
            ], home: home)
        // Glob, where * crosses / as in bash's [[ == ]].
        #expect(matcher.protects("/Users/alex/Library/Caches/JetBrains2026/IntelliJ/index"))
        #expect(matcher.protects("/Users/alex/Logs/app/today.log"))
        // A folder named without wildcards protects what is inside it.
        #expect(matcher.protects("/data/exact/inner/file"))
        #expect(matcher.protects("/data/exact/"))
        #expect(matcher.protects("/Users/alex/Library/Caches/com.example/sub"))
        // A parent of something protected is kept whole.
        #expect(matcher.protects("/Users/alex/.ollama"))
        #expect(matcher.protects("/data"))
        #expect(matcher.protects("/Users/alex/Library/Caches"))
        // A glob has no "inside" rule of its own.
        #expect(!matcher.protects("/Users/alex/Logs2"))
        #expect(!matcher.protects("/Users/alex/Library/Caches/Other"))
        #expect(!matcher.protects("/data/exactly"))
        // Doubled slashes in the target are collapsed first.
        #expect(matcher.protects("/data//exact"))
    }
}

// MARK: - M5: Clean's optional Terminal run

@Suite("Mole Terminal handoff (Clean only)", .serialized)
struct MoleHandoffTests {

    private func run(_ script: URL) async throws -> String {
        let process = MoleProcess(
            executable: "/bin/zsh", arguments: [script.path],
            environment: ["PATH": "/usr/bin:/bin", "HOME": NSTemporaryDirectory()],
            workingDirectory: NSTemporaryDirectory())
        let output = try await process.run()
        return output.stdout + output.stderr
    }

    private func handoff(
        _ folder: ConfigFolder, authorization: MoleAuthorization, takenAt: Date = Date()
    ) throws -> URL {
        let script = MoleHandoff.script(
            command: "print -r -- MOLE-RAN", authorization: authorization,
            takenAt: takenAt, directory: folder.url)
        return try MoleHandoff.write(script, in: folder.url)
    }

    @Test("The script runs Mole only if the settings files still match the preview")
    func rechecksBeforeRunning() async throws {
        let folder = try ConfigFolder()
        defer { folder.remove() }
        try folder.write("~/Library/Caches/Keep\n")
        let authorization = try MoleAuthorization.capture(
            configuration: MoleConfiguration(operation: .clean), directory: folder.url, generation: 0)

        let first = try handoff(folder, authorization: authorization)
        let ran = try await run(first)
        #expect(ran.contains("MOLE-RAN"))
        #expect(!FileManager.default.fileExists(atPath: first.path))
        #expect(!FileManager.default.fileExists(atPath: first.deletingLastPathComponent().path))

        try folder.write("~/Library/Caches/Keep\n~/Library/Caches/Added\n", to: "purge_paths")
        let refused = try await run(try handoff(folder, authorization: authorization))
        #expect(!refused.contains("MOLE-RAN"))
        #expect(refused.contains("project folders changed"))

        try FileManager.default.removeItem(at: folder.url.appendingPathComponent("purge_paths"))
        try folder.write("")
        let unprotected = try await run(try handoff(folder, authorization: authorization))
        #expect(!unprotected.contains("MOLE-RAN"))
        #expect(unprotected.contains("protected locations changed"))
    }

    @Test("The script refuses a preview older than fifteen minutes")
    func refusesExpired() async throws {
        let folder = try ConfigFolder()
        defer { folder.remove() }
        let authorization = try MoleAuthorization.capture(
            configuration: MoleConfiguration(operation: .clean), directory: folder.url, generation: 0)
        let output = try await run(
            try handoff(folder, authorization: authorization, takenAt: Date().addingTimeInterval(-3600)))
        #expect(!output.contains("MOLE-RAN"))
        #expect(output.contains("over 15 minutes old"))
    }

    @Test("Every handoff gets its own file in its own folder")
    func uniqueFiles() throws {
        let folder = try ConfigFolder()
        defer { folder.remove() }
        let first = try MoleHandoff.write("#!/bin/zsh\n", in: folder.url)
        let second = try MoleHandoff.write("#!/bin/zsh\n", in: folder.url)
        #expect(first != second)
        #expect(first.deletingLastPathComponent() != second.deletingLastPathComponent())
        let permissions = try FileManager.default.attributesOfItem(atPath: first.path)[.posixPermissions] as? Int
        #expect(permissions == 0o700)
    }

    @Test("What Terminal says matches what Mole 1.72 does")
    func honestIntro() {
        let clean = MoleHandoff.intro
        #expect(!clean.contains("asks before it changes anything"))
        #expect(clean.contains("permanently"))
        #expect(clean.contains("administrator session is already active"))
    }
}

// MARK: - M6: whether a preview can be acted on

@Suite("Mole preview plan checks")
struct MolePlanTests {

    @Test("An undated file list counts only if it was written after the preview started")
    func undatedListUsesModificationTime() {
        let started = Date()
        let undated = "=== User essentials ===\n/Users/alex/Library/Caches/x  # 1MB\n"
        #expect(!MoleCleanList.isCurrent(undated, modified: started.addingTimeInterval(-600), startedAt: started))
        #expect(!MoleCleanList.isCurrent(undated, modified: nil, startedAt: started))
        #expect(MoleCleanList.isCurrent(undated, modified: started.addingTimeInterval(3), startedAt: started))
        let dated = "# Mole Cleanup Preview - 2001-01-01 00:00:00\n" + undated
        #expect(!MoleCleanList.isCurrent(dated, modified: started.addingTimeInterval(3), startedAt: started))
    }

    @Test("Mole 1.72's real-run totals are read")
    func realRunSummaries() throws {
        let clean = try #require(MoleOutputParser.summary(in: "Clean complete\nRemoved: 1.20GB · 34 items\nFree space now: 30GB"))
        #expect(clean.bytes == 1_200_000_000)
        #expect(clean.itemCount == 34)
        let purge = try #require(MoleOutputParser.summary(in: "Estimated space freed: 4.42GB | Items: 52 | Free: 31GB"))
        #expect(purge.bytes == 4_420_000_000)
        #expect(purge.itemCount == 52)
        #expect(MoleOutputParser.summary(in: "Removed: Partially measured") == nil)
    }

    @Test("A total the listed rows can't account for blocks the run")
    func unaccountedBytes() {
        let paths = [MolePathEntry(section: "User essentials", path: "/Users/alex/Library/Caches/a", size: 100_000_000)]
        let honest = MolePreview(
            operation: .clean, categories: [], paths: paths,
            summary: MoleSummary(bytes: 100_400_000, itemCount: 1), notes: [], log: "")
        #expect(honest.executionBlocker == nil)
        let inflated = MolePreview(
            operation: .clean, categories: [], paths: paths,
            summary: MoleSummary(bytes: 900_000_000, itemCount: 9), notes: [], log: "")
        #expect(inflated.executionBlocker != nil)

        // No file list: Mole's own rows are what the table shows, and they account for it.
        let rowsOnly = MolePreview(
            operation: .clean,
            categories: [MoleCategory(name: "App caches", items: [MoleItem(name: "Cache", size: 50_000_000)])],
            paths: [], summary: MoleSummary(bytes: 50_000_000, itemCount: 5), notes: [], log: "")
        #expect(rowsOnly.accountedBytes == 50_000_000)
        #expect(rowsOnly.executionBlocker == nil)
    }

    @Test("Purge needs folders, and Uninstall needs removal rows for the chosen apps")
    func recognisedRows() {
        let purge = MolePreview(
            operation: .purge, categories: [], paths: [],
            summary: MoleSummary(bytes: 4_000_000_000, itemCount: 3), notes: [], log: "")
        #expect(purge.executionBlocker != nil)

        let emptyFolders = MolePreview(
            operation: .purge, categories: [],
            paths: [MolePathEntry(section: "Project artifacts", path: "/Users/alex/p/node_modules", size: 0)],
            summary: nil, notes: [], log: "")
        #expect(emptyFolders.executionBlocker == nil)

        let plan = MolePreview(
            operation: .uninstall, categories: [],
            paths: MoleOutputParser.uninstallPlan(in: MoleFixtures.uninstallPlan172, home: "/Users/alex"),
            summary: nil, notes: [], log: "")
        #expect(plan.executionBlocker == nil)
        #expect(plan.coversApps(["/Applications/DB Browser for SQLite.app"]))
        #expect(!plan.coversApps(["/Applications/Slack.app"]))
        #expect(!plan.coversApps([]))

        let keptOnly = MolePreview(
            operation: .uninstall, categories: [],
            paths: [MolePathEntry(section: "Personal data kept", path: "/Users/alex/Library/Preferences/x.plist", size: nil)],
            summary: nil, notes: [], log: "")
        #expect(keptOnly.executionBlocker != nil)
    }
}

// MARK: - M7 and M8

@Suite("Mole apps and run accounting")
struct MoleAppsAndTallyTests {

    @Test("Disker never offers itself, Apple's apps, nor a name Mole would read as an option")
    func offerableApps() {
        let apps = [
            MoleApp(name: "Safari", bundleID: "com.apple.Safari", source: "App", uninstallName: "Safari", path: "/Applications/Safari.app", sizeText: nil),
            MoleApp(name: "Chess", bundleID: nil, source: "App", uninstallName: "Chess", path: "/System/Applications/Chess.app", sizeText: nil),
            MoleApp(name: "Disker", bundleID: "com.example.disker", source: "App", uninstallName: "Disker", path: "/Applications/Disker.app", sizeText: nil),
            MoleApp(name: "Copy", bundleID: nil, source: "App", uninstallName: "Copy", path: "/Users/alex/Build/Disker.app/", sizeText: nil),
            MoleApp(name: "Sneaky", bundleID: "x.y", source: "App", uninstallName: "--all", path: "/Applications/Sneaky.app", sizeText: nil),
            MoleApp(name: "Slack", bundleID: "com.tinyspeck.slackmacgap", source: "App", uninstallName: "Slack", path: "/Applications/Slack.app", sizeText: nil),
        ]
        let offered = MoleApp.offerable(apps, excludingBundleID: "com.example.disker", path: "/Users/alex/Build/Disker.app")
        #expect(offered.map(\.name) == ["Slack"])
    }

    @Test("The tally belongs to one run, and knows when it knows nothing")
    func tallyBindsToRun() {
        var tally = MoleRunTally()
        #expect(!tally.hasEvidence)
        tally.absorb(
            [
                "# ========== clean run=111-1 session started at 2026-12-21 06:02:05 ==========",
                "[2026-12-21 06:03:38] [clean run=111-1] REMOVED /Users/alex/Library/Caches/a (1MB)",
                "[2026-12-21 06:03:38] [clean run=222-2] REMOVED /Users/alex/Library/Caches/b (9MB)",
                "# ========== clean run=222-2 session ended at 2026-12-21 06:03:58, 9 items, 9.0MB ==========",
                "[2026-12-21 06:03:39] [clean run=111-1] REMOVED /Users/alex/Library/Caches/c (2MB)",
                "# ========== clean run=111-1 session ended at 2026-12-21 06:04:58, 2 items, 3.0MB ==========",
            ], command: "clean")
        #expect(tally.runID == "111-1")
        #expect(tally.removedCount == 2)
        #expect(tally.removedBytes == 3_000_000)
        #expect(tally.sessionEnd?.items == 2)
        #expect(tally.hasEvidence)
    }
}

import Darwin
import Foundation
import Testing

@testable import DiskerCore

/// A temporary folder with its real path (no `/var` → `/private/var` link in it), so path
/// checks in scripts compare like with like. Nothing here touches the real Trash.
private struct Sandbox {
    let root: String

    init() throws {
        let base = NSTemporaryDirectory() + "disker-removal-\(UUID().uuidString)"
        try FileManager.default.createDirectory(atPath: base, withIntermediateDirectories: true)
        guard let resolved = realpath(base, nil) else { throw CocoaError(.fileNoSuchFile) }
        root = String(cString: resolved)
        free(resolved)
    }

    @discardableResult
    func file(_ relative: String, bytes: Int = 10) throws -> String {
        let path = root + "/" + relative
        try FileManager.default.createDirectory(
            atPath: (path as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
        try Data(repeating: 7, count: bytes).write(to: URL(fileURLWithPath: path))
        return path
    }

    func folder(_ relative: String) throws -> String {
        let path = root + "/" + relative
        try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
        return path
    }

    func exists(_ path: String) -> Bool { FileManager.default.fileExists(atPath: path) }

    func remove() { try? FileManager.default.removeItem(atPath: root) }
}

/// Moves into a folder inside the sandbox, standing in for the Trash.
private func fakeTrash(_ folder: String) -> RemovalExecutor {
    RemovalExecutor { url in
        try FileManager.default.moveItem(
            at: url, to: URL(fileURLWithPath: folder).appendingPathComponent(UUID().uuidString))
    }
}

enum RemovalFixtures {
    /// Mole 1.72's plan for two apps, in the shape `batch.sh` prints it.
    static let twoApps = """
        ○ DRY RUN MODE, No app files or settings will be modified

        ◎ Matched 2 app(s):
        1. FreeScaler  102.2MB  |  Last: 2y ago
        2. LaTeXiT  17.8MB  |  Last: 3y ago


        Files to be removed:
        ◎ FreeScaler , 102.2MB
          ✓ /Applications/FreeScaler.app , 102.2MB
          ✓ ~/Library/Caches/it.murus.FreeScaler , 3MB
          ✓ ~/Library/Caches/it.murus.FreeScaler/Sub , 1MB
          ◎ System: /Library/LaunchDaemons/it.murus.helper.plist , 4KB
          ◎ Review only: /private/var/db/receipts/it.murus.FreeScaler.bom , 45KB
        ◎ LaTeXiT [Brew] , 17.8MB
          ✓ /Applications/LaTeXiT.app , 17.8MB

        Personal data kept:
          ⊙ ~/Library/Containers/it.murus.FreeScaler
          ⊙ ~/Library/Preferences/fr.chachatelier.pierre.LaTeXiT.plist

        D choose personal data

        Dry run complete; the list above is the plan and no apps were removed.
        """

    static let officialUninstaller = """
        ○ DRY RUN MODE, No app files or settings will be modified

        ◎ Matched 1 app(s):
        1. Malwarebytes  50.6MB  |  Last: 2y ago

        Malwarebytes requires the official Malwarebytes uninstaller
        """

    static let optimizeDryRun = """
        ➤ Network Cache Refresh
          ○ DNS cache refreshed

        ➤ Network Stack Refresh
          ○ Network stack already optimal

        ➤ Permission Repair
          ○ User directory permissions repaired
          ○ File access issues resolved

        ➤ Spotlight Optimization
          ○ Spotlight indexing is disabled

        ➤ Periodic Maintenance
          ○ Periodic maintenance skipped (not available on this macOS version)

        ➤ Launch Agents Cleanup
          ◎ Launch Agent Glimpse: program missing at /Applications/Glimpse.app/Contents/MacOS/Glimpse

        ======================================================================
        Dry Run Complete, No Changes Made
        Would apply 5 optimizations
        10 unchanged | 2 skipped | 1 unavailable | 1 need attention
        Run without --dry-run to apply these changes
        ======================================================================
        """
}

// MARK: - Reading Mole's plan

@Suite("Uninstall plan and Optimize output")
struct UninstallPlanTests {

    @Test("Each row is filed by what happens to it, under the app it belongs to")
    func sections() {
        typealias Section = MolePreview.UninstallSection
        let rows = MoleOutputParser.uninstallPlan(in: RemovalFixtures.twoApps, home: "/Users/alex")
        let removed = rows.filter { $0.section == Section.removed }
        #expect(removed.map(\.path) == [
            "/Applications/FreeScaler.app", "/Users/alex/Library/Caches/it.murus.FreeScaler",
            "/Users/alex/Library/Caches/it.murus.FreeScaler/Sub", "/Applications/LaTeXiT.app",
        ])
        #expect(removed.map(\.group) == ["FreeScaler", "FreeScaler", "FreeScaler", "LaTeXiT"])
        #expect(rows.filter { $0.section == Section.system }.map(\.path) == ["/Library/LaunchDaemons/it.murus.helper.plist"])
        #expect(rows.filter { $0.section == Section.reviewOnly }.map(\.path) == ["/private/var/db/receipts/it.murus.FreeScaler.bom"])
        #expect(rows.filter { $0.section == Section.kept }.count == 2)
        // Only removed and system rows count as removals.
        #expect(rows.filter(MolePreview.isUninstallRemoval).count == 5)
    }

    @Test("An app that needs its maker's uninstaller is said so, in Mole's words")
    func officialUninstaller() {
        #expect(MoleOutputParser.uninstallPlan(in: RemovalFixtures.officialUninstaller).isEmpty)
        #expect(MoleOutputParser.uninstallRefusal(in: RemovalFixtures.officialUninstaller)
            == "Malwarebytes requires the official Malwarebytes uninstaller")
        #expect(MoleOutputParser.uninstallRefusal(in: RemovalFixtures.twoApps) == nil)
    }

    @Test("Optimize's closing banner, line by line")
    func optimizeSummary() {
        #expect(MoleOutputParser.optimizeSummary(in: RemovalFixtures.optimizeDryRun) == [
            "Dry Run Complete, No Changes Made", "Would apply 5 optimizations",
            "10 unchanged | 2 skipped | 1 unavailable | 1 need attention",
            "Run without --dry-run to apply these changes",
        ])
        #expect(MoleOutputParser.optimizeSummary(in: "no banner here").isEmpty)
    }
}

// MARK: - What may be removed at all

@Suite("Removal guard")
struct RemovalGuardTests {
    let home = "/Users/alex"

    @Test("Folders other things live in, and macOS itself, are refused")
    func refusesContainers() {
        for path in [
            "/", "/Applications", "/Library", "/System", "/Users", "/usr/local", home,
            home + "/Library", home + "/Downloads", home + "/Library/Preferences",
            home + "/Library/Application Support", "/Library/LaunchDaemons",
            "/System/Library/CoreServices/Finder.app", "/usr/bin/zip", "/private/var/db/receipts/x.bom",
            home + "/.Trash/old.dmg", "relative/path", home + "/Downloads/../Documents",
            home + "//Downloads/x.dmg", home + "/Downloads/./x.dmg",
        ] {
            #expect(RemovalGuard.refusal(for: path, home: home) != nil, "\(path) should be refused")
        }
    }

    @Test("Ordinary apps, leftovers and downloads are allowed")
    func allowsItems() {
        for path in [
            "/Applications/Slack.app", home + "/Downloads/Setup.dmg",
            home + "/Library/Preferences/com.tinyspeck.slackmacgap.plist",
            home + "/Library/Application Support/Slack", "/Library/LaunchDaemons/com.example.helper.plist",
            "/System/Volumes/Data/Applications/Slack.app",
        ] {
            #expect(RemovalGuard.refusal(for: path, home: home) == nil, "\(path) should be allowed")
        }
    }

    @Test("Disker never removes itself, or a folder that holds it")
    func ownBundle() {
        let own = "/Applications/Disker.app"
        #expect(RemovalGuard.isOwnBundle("/Applications/Disker.app", ownBundlePath: own))
        #expect(RemovalGuard.isOwnBundle("/Applications/Disker.app/Contents/MacOS/Disker", ownBundlePath: own))
        #expect(!RemovalGuard.isOwnBundle("/Applications/Disker Helper.app", ownBundlePath: own))
    }

    @Test("An administrator move refuses a path below a folder the user could swap")
    func adminAncestors() {
        let writable: Set<String> = ["/Applications", "/Users/alex", "/Users/alex/Library"]
        let check = { (path: String) in RemovalGuard.adminRefusal(for: path) { writable.contains($0) } }
        #expect(check("/Applications/Root Owned.app") == nil)
        #expect(check("/Library/LaunchDaemons/com.example.plist") == nil)
        #expect(check("/Users/alex/Library/Helpers/tool") != nil)
    }
}

// MARK: - From a preview to the exact paths

@Suite("Removal planner")
struct RemovalPlannerTests {
    let home = "/Users/alex"

    private func installerPreview() -> MolePreview {
        MolePreview(
            operation: .installer, categories: [],
            paths: [
                MolePathEntry(section: "Downloads", path: home + "/Downloads/App.dmg", size: 100),
                MolePathEntry(section: "Downloads", path: home + "/Downloads/Tool.pkg", size: 50),
                MolePathEntry(section: "Downloads", path: home + "/Downloads/Bundle.zip", size: 20),
            ],
            summary: nil, notes: [], log: "")
    }

    @Test("Installers: exactly the ticked ones, each from the preview")
    func installers() throws {
        let preview = installerPreview()
        let targets = try RemovalPlanner.installerTargets(
            preview: preview, selected: [home + "/Downloads/Tool.pkg"], home: home)
        #expect(targets.map(\.path) == [home + "/Downloads/Tool.pkg"])
        #expect(targets.first?.size == 50)
        #expect(targets.allSatisfy { !$0.needsAdmin })

        #expect(throws: RemovalPlanner.Refusal.nothingChosen) {
            try RemovalPlanner.installerTargets(preview: preview, selected: [], home: home)
        }
        #expect(throws: RemovalPlanner.Refusal.notInPreview(home + "/Documents/Thesis.pdf")) {
            try RemovalPlanner.installerTargets(
                preview: preview, selected: [home + "/Downloads/App.dmg", home + "/Documents/Thesis.pdf"],
                home: home)
        }
    }

    @Test("Installers: a listed path that isn't an installer, or isn't safe, is refused")
    func installerGuard() {
        let preview = MolePreview(
            operation: .installer, categories: [],
            paths: [
                MolePathEntry(section: "Downloads", path: home + "/Downloads/notes.txt", size: 1),
                MolePathEntry(section: "Downloads", path: home + "/Downloads", size: 1),
            ],
            summary: nil, notes: [], log: "")
        #expect(throws: RemovalPlanner.Refusal.self) {
            try RemovalPlanner.installerTargets(preview: preview, selected: [home + "/Downloads/notes.txt"], home: home)
        }
        #expect(throws: RemovalPlanner.Refusal.self) {
            try RemovalPlanner.installerTargets(preview: preview, selected: [home + "/Downloads"], home: home)
        }
    }

    @Test("Installers start with disk images and packages ticked, zips not")
    func defaultSelection() {
        #expect(RemovalPlanner.defaultInstallerSelection(installerPreview()) == [
            home + "/Downloads/App.dmg", home + "/Downloads/Tool.pkg",
        ])
    }

    private func uninstallPreview() -> MolePreview {
        MolePreview(
            operation: .uninstall, categories: [],
            paths: MoleOutputParser.uninstallPlan(in: RemovalFixtures.twoApps, home: home),
            summary: nil, notes: [], log: "")
    }

    @Test("Uninstall: the plan's removal rows, never kept data or review-only rows")
    func uninstall() throws {
        let targets = try RemovalPlanner.uninstallTargets(
            preview: uninstallPreview(),
            appPaths: ["/Applications/FreeScaler.app", "/Applications/LaTeXiT.app"],
            ownBundlePath: "/Applications/Disker.app", home: home)
        #expect(targets.map(\.path) == [
            "/Applications/FreeScaler.app", home + "/Library/Caches/it.murus.FreeScaler",
            "/Library/LaunchDaemons/it.murus.helper.plist", "/Applications/LaTeXiT.app",
        ])
        // The nested cache row goes with its parent, and only the system row needs a password.
        #expect(targets.filter(\.needsAdmin).map(\.path) == ["/Library/LaunchDaemons/it.murus.helper.plist"])
        #expect(!targets.contains { $0.path.contains("receipts") || $0.path.contains("Containers") })
    }

    @Test("Uninstall: refused for apps the plan doesn't cover, and for Disker itself")
    func uninstallRefusals() {
        #expect(throws: RemovalPlanner.Refusal.appsNotCovered) {
            try RemovalPlanner.uninstallTargets(
                preview: self.uninstallPreview(), appPaths: ["/Applications/Slack.app"],
                ownBundlePath: "/Applications/Disker.app", home: self.home)
        }
        #expect(throws: RemovalPlanner.Refusal.ownApp) {
            try RemovalPlanner.uninstallTargets(
                preview: self.uninstallPreview(), appPaths: ["/Applications/FreeScaler.app"],
                ownBundlePath: "/Applications/FreeScaler.app/Contents/Helpers/Disker.app", home: self.home)
        }
    }
}

// MARK: - Moving to the Trash

@Suite("Removal executor")
struct RemovalExecutorTests {

    @Test("Moves what still matches the preview, and leaves what changed or vanished")
    func identityChecks() throws {
        let box = try Sandbox()
        defer { box.remove() }
        let trash = try box.folder("Trash")
        let same = try box.file("Downloads/Same.dmg")
        let replaced = try box.file("Downloads/Replaced.dmg")
        let vanished = try box.file("Downloads/Vanished.dmg")
        let unseen = try box.file("Downloads/Unseen.dmg")
        let identities = FileIdentity.capture([same, replaced, vanished])

        // Replaced by a different file of the same name after the preview.
        try FileManager.default.removeItem(atPath: replaced)
        try box.file("Downloads/Replaced.dmg", bytes: 99)
        try FileManager.default.removeItem(atPath: vanished)

        let targets = [same, replaced, vanished, unseen].map { RemovalTarget(path: $0, size: 10) }
        let outcome = fakeTrash(trash).run(targets, identities: identities, isCancelled: { false })
        #expect(outcome.moved.map(\.path) == [same])
        #expect(Set(outcome.failed.map(\.target.path)) == [replaced, vanished, unseen])
        #expect(!box.exists(same))
        #expect(box.exists(replaced) && box.exists(unseen))
        #expect(outcome.movedBytes == 10)
    }

    @Test("A permission problem is handed on for an administrator, not reported as done")
    func permission() throws {
        let box = try Sandbox()
        defer { box.remove() }
        let path = try box.file("Locked.pkg")
        let executor = RemovalExecutor { _ in throw CocoaError(.fileWriteNoPermission) }
        let target = RemovalTarget(path: path, size: 1)
        let outcome = executor.run([target], identities: FileIdentity.capture([path]), isCancelled: { false })
        #expect(outcome.needsAdmin == [target])
        #expect(outcome.moved.isEmpty && outcome.failed.isEmpty)
    }

    @Test("Stop leaves the rest untouched, and system rows always wait for an administrator")
    func cancellation() throws {
        let box = try Sandbox()
        defer { box.remove() }
        let trash = try box.folder("Trash")
        let first = try box.file("a.dmg")
        let second = try box.file("b.dmg")
        let system = RemovalTarget(path: try box.file("c.plist"), size: 1, needsAdmin: true)
        let counter = Counter()
        let outcome = fakeTrash(trash).run(
            [RemovalTarget(path: first, size: 1), RemovalTarget(path: second, size: 1), system],
            identities: FileIdentity.capture([first, second, system.path]),
            isCancelled: { counter.next() > 1 })
        #expect(outcome.moved.map(\.path) == [first])
        #expect(outcome.notReached.map(\.path) == [second])
        #expect(outcome.needsAdmin == [system])
        #expect(box.exists(second) && box.exists(system.path))
    }
}

private final class Counter: @unchecked Sendable {
    private var value = 0
    private let lock = NSLock()
    func next() -> Int {
        lock.lock()
        defer { lock.unlock() }
        value += 1
        return value
    }
}

// MARK: - Administrator steps

@Suite("Administrator steps", .serialized)
struct AdminStepTests {

    /// Runs the script without root. `permit` defaults to a path that always exists.
    private func runAsUser(_ steps: [AdminStep], permit: String = "/", owner: pid_t = getpid()) async throws -> [Bool?] {
        let process = MoleProcess(
            executable: "/bin/sh", arguments: ["-c", AdminScript.script(for: steps, permit: permit, owner: owner)],
            environment: ["PATH": "/usr/bin:/bin"], workingDirectory: "/")
        let output = try await process.run()
        return AdminScript.results(in: output.stdout, count: steps.count)
    }

    @Test("Each step reports on its own line; a silent step counts as not run")
    func results() {
        #expect(AdminScript.results(in: "DISKER_STEP_OK 0\nDISKER_STEP_FAIL 2\nnoise\nDISKER_STEP_OK 9\n", count: 3)
            == [true, nil, false])
    }

    @Test("After Stop, no administrator step starts, even once the password is entered")
    func stopWithdrawsPermit() async throws {
        let box = try Sandbox()
        defer { box.remove() }
        let permit = try box.file("It's a permit")
        let kept = box.root + "/kept"
        let steps = [
            AdminStep(id: "a", title: "A", command: "rm \(MoleConfiguration.shellQuoted(permit))"),
            AdminStep(id: "b", title: "B", command: "touch \(MoleConfiguration.shellQuoted(kept))"),
        ]
        // The first step stands in for a Stop pressed while it runs.
        #expect(try await runAsUser(steps, permit: permit) == [true, nil])
        #expect(!box.exists(kept))
        #expect(try await runAsUser(steps, permit: permit) == [nil, nil])
        #expect(!box.exists(kept))
    }

    @Test("After Stop, Disker waits for the step in hand and nothing after it runs")
    func stopWaitsForStepInHand() async throws {
        let box = try Sandbox()
        defer { box.remove() }
        let quoted = { (name: String) in MoleConfiguration.shellQuoted(box.root + "/" + name) }
        let steps = [
            AdminStep(id: "a", title: "A", command: "touch \(quoted("began")); sleep 1; touch \(quoted("landed"))"),
            AdminStep(id: "b", title: "B", command: "touch \(quoted("after"))"),
        ]
        let permit = try #require(AdminPermit())
        #expect(!permit.isHeld)
        let run = Task { try await runAsUser(steps, permit: permit.path) }
        while !box.exists(box.root + "/began") { try await Task.sleep(for: .milliseconds(10)) }
        #expect(permit.isHeld)

        permit.withdraw()
        // Cancelled, as the real caller is.
        let waiting = Task { await permit.waitForScript() }
        waiting.cancel()
        await waiting.value
        #expect(box.exists(box.root + "/landed"))
        #expect(!permit.isHeld)
        #expect(try await run.value == [true, nil])
        #expect(!box.exists(box.root + "/after"))
    }

    @Test("If Disker has gone, the script ends at once and runs nothing", .timeLimit(.minutes(1)))
    func ownerGone() async throws {
        let box = try Sandbox()
        defer { box.remove() }
        // A pipe nobody writes to, as a crash leaves behind: opening it would never return.
        let abandoned = box.root + "/permit"
        try #require(mkfifo(abandoned, 0o600) == 0)
        // A process that has already ended and been reaped stands in for Disker.
        let gone = Process()
        gone.executableURL = URL(fileURLWithPath: "/usr/bin/true")
        try gone.run()
        gone.waitUntilExit()

        let kept = box.root + "/kept"
        let steps = [AdminStep(id: "a", title: "A", command: "touch \(MoleConfiguration.shellQuoted(kept))")]
        #expect(try await runAsUser(steps, permit: abandoned, owner: gone.processIdentifier) == [nil])
        #expect(!box.exists(kept))
    }

    @Test("Stopped before it starts, the administrator prompt never opens")
    func cancelledBeforePrompt() async {
        let task = Task {
            // Holds until the cancellation below has landed, so nothing is ever launched.
            while !Task.isCancelled { await Task.yield() }
            return await AdminScript.run([AdminStep(id: "a", title: "A", command: "true")], prompt: "Test")
        }
        task.cancel()
        #expect(await task.value == .stopped)
    }

    @Test("The Trash move runs without anything spliced in, and never overwrites")
    func trashMove() async throws {
        let box = try Sandbox()
        defer { box.remove() }
        let trash = try box.folder("Trash")
        let odd = try box.file("Apps/It's \"odd\" $(touch pwned).app")
        let clash = try box.file("Apps/Clash.plist")
        try box.file("Trash/Clash.plist", bytes: 3)
        let missing = box.root + "/Apps/Missing.app"

        let steps = AdminScript.trashSteps(
            for: [odd, clash, missing].map { RemovalTarget(path: $0, size: 1, needsAdmin: true) },
            trash: trash, userID: getuid())
        let results = try await runAsUser(steps)
        #expect(results == [true, true, false])
        #expect(!box.exists(odd) && !box.exists(clash))
        #expect(box.exists(trash + "/It's \"odd\" $(touch pwned).app"))
        #expect(box.exists(trash + "/Clash.plist 1"))
        #expect((try? Data(contentsOf: URL(fileURLWithPath: trash + "/Clash.plist")))?.count == 3)
        #expect(!box.exists("/pwned") && !box.exists(box.root + "/pwned"))
    }

    @Test("The Trash move refuses a path whose folder became a link")
    func linkedParent() async throws {
        let box = try Sandbox()
        defer { box.remove() }
        let trash = try box.folder("Trash")
        let real = try box.file("Real/victim.plist")
        try FileManager.default.createSymbolicLink(atPath: box.root + "/Linked", withDestinationPath: box.root + "/Real")
        let steps = AdminScript.trashSteps(
            for: [RemovalTarget(path: box.root + "/Linked/victim.plist", size: 1, needsAdmin: true)],
            trash: trash, userID: getuid())
        #expect(try await runAsUser(steps) == [false])
        #expect(box.exists(real))
    }

    @Test("Optimize's administrator steps are only the ones Mole's preview announced")
    func optimizeSteps() {
        let categories = MoleOutputParser.categories(in: RemovalFixtures.optimizeDryRun)
        let steps = OptimizeAdminSteps.steps(in: categories, userID: 501)
        #expect(steps.map(\.id) == ["dns", "permissions"])
        #expect(steps[1].command == "diskutil resetUserPermissions / 501")
        #expect(OptimizeAdminSteps.tasks(for: steps) == ["Network Cache Refresh", "Permission Repair"])

        // Mole's other wordings for the same tasks mean there is nothing to do.
        let quiet = MoleOutputParser.categories(in: """
            ➤ Network Cache Refresh
              ○ DNS cache refresh skipped, active VPN detected
            ➤ Network Stack Refresh
              ○ Network routing table refreshed
              ○ ARP cache cleared
            """)
        #expect(OptimizeAdminSteps.steps(in: quiet).map(\.id) == ["route", "arp"])
    }

    @Test("Homebrew tokens are passed on only when they can't be read as options")
    func homebrewTokens() {
        #expect(HomebrewCask.uninstallArguments(token: "db-browser-for-sqlite") == ["uninstall", "--cask", "db-browser-for-sqlite"])
        #expect(HomebrewCask.uninstallArguments(token: "font-fira-code@3") != nil)
        #expect(HomebrewCask.uninstallArguments(token: "--zap") == nil)
        #expect(HomebrewCask.uninstallArguments(token: "a b") == nil)
        #expect(HomebrewCask.uninstallArguments(token: "") == nil)
    }
}

// MARK: - Finding installers

@Suite("Installer scanner")
struct InstallerScannerTests {

    @Test("Mole's rules: two levels deep, files only, installers and installer zips")
    func scan() throws {
        let box = try Sandbox()
        defer { box.remove() }
        let top = try box.file("Downloads/Top.dmg", bytes: 30)
        let nested = try box.file("Downloads/Apps/Nested.PKG", bytes: 20)
        try box.file("Downloads/Apps/Deeper/TooDeep.dmg")
        try box.file("Downloads/notes.txt")
        let appZip = try box.file("Downloads/AppInside.zip", bytes: 10)
        try box.file("Downloads/Photos.zip")
        try FileManager.default.createSymbolicLink(atPath: box.root + "/Downloads/Link.dmg", withDestinationPath: top)

        let scanner = InstallerScanner(
            locations: [InstallerScanner.Location(label: "Downloads", url: URL(fileURLWithPath: box.root + "/Downloads"))],
            listZip: { url in
                url.lastPathComponent == "AppInside.zip" ? ["Tool.app/", "Tool.app/Contents/Info.plist"] : ["IMG_1.jpg"]
            })
        let result = scanner.scan()
        #expect(result.entries.map(\.path) == [top, nested, appZip])
        #expect(result.entries.allSatisfy { $0.section == "Downloads" })
        #expect(result.entries.first?.size == 30)
        #expect(Set(result.identities.keys) == [top, nested, appZip])
    }

    @Test("A zip counts only when an app, package, image or archive is in its first 50 entries")
    func zipRule() {
        #expect(InstallerScanner.zipLooksLikeInstaller(["Setup.pkg"]))
        #expect(InstallerScanner.zipLooksLikeInstaller(["Folder/", "Folder/App.app/Contents/x"]))
        #expect(!InstallerScanner.zipLooksLikeInstaller(["report.pdf", "apple.txt"]))
        let late = Array(repeating: "x.txt", count: 50) + ["Setup.dmg"]
        #expect(!InstallerScanner.zipLooksLikeInstaller(late))
    }

    @Test("Mole's scan locations, in Mole's order")
    func locations() {
        let locations = InstallerScanner.defaultLocations(home: "/Users/alex")
        #expect(locations.first?.url.path == "/Users/alex/Downloads")
        #expect(locations.contains { $0.url.path == "/Users/alex/Library/Caches/Homebrew" })
        #expect(locations.count == 12)
    }
}

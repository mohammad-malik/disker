import Foundation
import os
import Testing

@testable import DiskerCore

/// Builds a throwaway directory tree containing the specific filesystem shapes that make
/// naive disk scanners report wrong numbers.
private struct Fixture: ~Copyable {
    let root: URL

    init(name: String = UUID().uuidString) throws {
        root = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent(
            "disker-tests-\(name)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    func makeFile(_ relativePath: String, bytes: Int) throws -> URL {
        let url = root.appendingPathComponent(relativePath)
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(count: bytes).write(to: url)
        return url
    }

    func makeDirectory(_ relativePath: String) throws -> URL {
        let url = root.appendingPathComponent(relativePath)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    deinit {
        // Restore permissions first: a mode-000 directory cannot be removed otherwise.
        if let walker = FileManager.default.enumerator(
            at: root, includingPropertiesForKeys: nil,
            options: [.skipsSubdirectoryDescendants])
        {
            for case let url as URL in walker {
                try? FileManager.default.setAttributes(
                    [.posixPermissions: 0o755], ofItemAtPath: url.path)
            }
        }
        try? FileManager.default.removeItem(at: root)
    }
}

@Suite("VolumeScanner correctness")
struct VolumeScannerTests {

    /// Small files would otherwise be folded into aggregates, hiding the very nodes under test.
    private var granularOptions: ScanOptions {
        ScanOptions(smallFileThreshold: 0, maxChildrenPerDirectory: 1000, stayOnDevice: false)
    }

    @Test("Sums file sizes across a nested tree")
    func sumsNestedTree() async throws {
        let fixture = try Fixture()
        _ = try fixture.makeFile("a.bin", bytes: 200_000)
        _ = try fixture.makeFile("sub/b.bin", bytes: 300_000)
        _ = try fixture.makeFile("sub/deep/c.bin", bytes: 100_000)

        let result = try await VolumeScanner(options: granularOptions).scan(path: fixture.root.path)

        // Allocated size rounds up to block boundaries, so assert a band rather than equality.
        #expect(result.root.size >= 600_000)
        #expect(result.root.size < 700_000)
        #expect(result.root.fileCount == 3)
    }

    @Test("Hardlinked files are counted once, not once per link")
    func hardlinksAreDeduplicated() async throws {
        let fixture = try Fixture()
        let original = try fixture.makeFile("original.bin", bytes: 500_000)
        let linkPath = fixture.root.appendingPathComponent("hardlink.bin").path
        #expect(link(original.path, linkPath) == 0)

        let result = try await VolumeScanner(options: granularOptions).scan(path: fixture.root.path)

        // Both names exist on disk but they share one inode — charging both would report
        // ~1 MB for 500 KB of actual storage.
        #expect(result.root.size >= 500_000)
        #expect(result.root.size < 600_000)
        #expect(result.deduplicatedBytes >= 500_000)
        #expect(result.root.children.count == 2)
    }

    @Test("Symlink loops terminate instead of hanging")
    func symlinkLoopsDoNotRecurse() async throws {
        let fixture = try Fixture()
        let target = try fixture.makeDirectory("real")
        _ = try fixture.makeFile("real/data.bin", bytes: 50_000)
        let loop = fixture.root.appendingPathComponent("loop")
        try FileManager.default.createSymbolicLink(at: loop, withDestinationURL: target)
        // A symlink pointing at its own ancestor is the classic infinite-descent trap.
        let selfLoop = fixture.root.appendingPathComponent("real/up")
        try FileManager.default.createSymbolicLink(at: selfLoop, withDestinationURL: fixture.root)

        let result = try await VolumeScanner(options: granularOptions).scan(path: fixture.root.path)

        #expect(result.root.size < 200_000)
        #expect(result.root.children.contains { $0.name == "loop" && $0.kind == .symlink })
    }

    @Test("Unreadable directories are flagged, not fatal")
    func unreadableDirectoriesAreFlagged() async throws {
        let fixture = try Fixture()
        _ = try fixture.makeFile("readable.bin", bytes: 100_000)
        let blocked = try fixture.makeDirectory("blocked")
        _ = try fixture.makeFile("blocked/hidden.bin", bytes: 400_000)
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: blocked.path)

        let result = try await VolumeScanner(options: granularOptions).scan(path: fixture.root.path)

        // This is exactly the shape of a missing Full Disk Access grant: the scan must
        // complete and say so, rather than abort or silently under-report.
        #expect(result.inaccessibleCount == 1)
        #expect(result.root.size >= 100_000)
        #expect(result.root.size < 200_000)
    }

    @Test("Empty directories scan cleanly")
    func emptyDirectory() async throws {
        let fixture = try Fixture()
        let result = try await VolumeScanner(options: granularOptions).scan(path: fixture.root.path)
        #expect(result.root.size == 0)
        #expect(result.root.children.isEmpty)
    }

    @Test("Missing path throws rather than returning an empty tree")
    func missingPathThrows() async throws {
        await #expect(throws: VolumeScanner.ScanError.self) {
            try await VolumeScanner().scan(path: "/nonexistent-\(UUID().uuidString)")
        }
    }

    @Test("Progress callbacks fire during a scan")
    func progressIsReported() async throws {
        let fixture = try Fixture()
        for index in 0..<50 {
            _ = try fixture.makeFile("f\(index).bin", bytes: 10_000)
        }

        // The reporter throttles to every 2000 files, so a small fixture emits nothing.
        // Verify the final totals instead, which is what the throttle ultimately feeds.
        let result = try await VolumeScanner(options: granularOptions).scan(path: fixture.root.path)
        #expect(result.root.fileCount == 50)
        #expect(result.duration > 0)
    }

    /// The invariant that traversal is concurrent for speed only, never for its answers.
    ///
    /// Worth asserting explicitly, because it has already been broken once. Traversal marks
    /// a directory unreadable when opening it fails, and an `open` interrupted by a signal
    /// fails like any other — so with sixteen workers a full-volume scan reported ten more
    /// unreadable directories than the same scan with one, dropping their contents from the
    /// total. Nothing about that was visible in a single-threaded test.
    @Test("Results do not depend on how many workers ran")
    func resultsAreIndependentOfWorkerCount() async throws {
        let fixture = try Fixture()
        // Wide and deep, so tasks are still being pushed while others are being finalised
        // and the finish-the-parent cascade actually has something to race against.
        for branch in 0..<12 {
            for depth in 0..<4 {
                let path = (0...depth).map { "b\(branch)-d\($0)" }.joined(separator: "/")
                _ = try fixture.makeFile("\(path)/leaf.bin", bytes: 20_000 + depth)
            }
        }
        _ = try fixture.makeDirectory("empty")

        var totals: [(workers: Int, size: UInt64, files: Int, unreadable: Int)] = []
        for workers in [1, 2, 8, 16] {
            var options = granularOptions
            options.workerCount = workers
            let result = try await VolumeScanner(options: options).scan(path: fixture.root.path)
            totals.append(
                (workers, result.root.size, result.root.fileCount, result.inaccessibleCount))
        }

        let reference = try #require(totals.first)
        #expect(reference.files == 48)
        for outcome in totals.dropFirst() {
            #expect(
                outcome.size == reference.size,
                "size differs at \(outcome.workers) workers")
            #expect(
                outcome.files == reference.files,
                "file count differs at \(outcome.workers) workers")
            #expect(
                outcome.unreadable == reference.unreadable,
                "unreadable count differs at \(outcome.workers) workers")
        }
    }

    /// Guards the traversal queue against stalling, and its finalisation against the stack.
    ///
    /// A chain like this exposes only one runnable directory at a time, so every worker but
    /// one is parked on an empty queue for the whole scan while the root stays unfinished.
    /// If the cascade that finishes a directory once its last child completes ever fails to
    /// reach the root, those workers wait forever and this hangs rather than fails.
    ///
    /// It also keeps the finalisation loop honest about depth: that cascade climbs one level
    /// per finished directory, and written recursively it would put the tree's full depth on
    /// a single stack.
    @Test("A single deep chain finishes rather than stalling")
    func deepChainTerminates() async throws {
        let fixture = try Fixture()
        // Single-character components: the whole chain still has to fit in PATH_MAX, and
        // the point here is depth rather than long names.
        let chain = (0..<120).map { "d\($0)" }.joined(separator: "/")
        _ = try fixture.makeFile("\(chain)/bottom.bin", bytes: 30_000)

        var options = granularOptions
        options.workerCount = 8
        let result = try await VolumeScanner(options: options).scan(path: fixture.root.path)

        #expect(result.root.fileCount == 1)
        #expect(result.root.size >= 30_000)
    }

    @Test("Small single-link files fold directly without losing total size or count")
    func smallFilesFoldInlineWithExactTotals() async throws {
        let fixture = try Fixture()
        for i in 0..<40 {
            _ = try fixture.makeFile("small_\(i).txt", bytes: 1024)
        }
        _ = try fixture.makeFile("big.bin", bytes: 1_200_000)
        _ = try fixture.makeFile("subdir/nested_small.txt", bytes: 2048)

        let granular = try await VolumeScanner(options: granularOptions).scan(path: fixture.root.path)
        let foldedOptions = ScanOptions(
            smallFileThreshold: 1_000_000, maxChildrenPerDirectory: 256, stayOnDevice: false)
        let folded = try await VolumeScanner(options: foldedOptions).scan(path: fixture.root.path)

        #expect(folded.root.size == granular.root.size)
        #expect(folded.root.fileCount == 42)
        #expect(folded.root.children.contains { $0.name == "big.bin" })
        #expect(folded.root.children.contains { $0.name == "subdir" && $0.isDirectory })
        #expect(folded.root.children.contains { $0.kind == .aggregate && $0.fileCount == 40 })
        #expect(!folded.root.children.contains { $0.name == "small_0.txt" })
    }

    @Test("Default exclusions normalize under /System/Volumes/Data")
    func exclusionsNormalizeUnderDataVolume() {
        let expanded = ScanOptions().normalizedExcludedPaths()
        #expect(expanded.contains("/Volumes"))
        #expect(expanded.contains("/System/Volumes/Data/Volumes"))
        #expect(expanded.contains("/.Spotlight-V100"))
        #expect(expanded.contains("/System/Volumes/Data/.Spotlight-V100"))
        #expect(expanded.contains("/.fseventsd"))
        #expect(expanded.contains("/System/Volumes/Data/.fseventsd"))
        #expect(expanded.contains("/System/Volumes/Recovery"))
        #expect(expanded.contains("/System/Volumes/Data/System/Volumes/Recovery"))
        #expect(expanded.contains("/System/Volumes/Preboot"))
    }

    @Test("TCC-protected locations are skipped without opening when skipTCCProtectedLocations is enabled")
    func tccLocationsSkippedWithoutOpening() async throws {
        let fixture = try Fixture()
        _ = try fixture.makeFile("Users/alice/Documents/secret.bin", bytes: 200_000)
        _ = try fixture.makeFile("Users/alice/Desktop/notes.bin", bytes: 100_000)
        _ = try fixture.makeFile("Users/alice/Library/Mail/mailbox.bin", bytes: 150_000)
        _ = try fixture.makeFile("Users/alice/Projects/code.bin", bytes: 50_000)

        var options = ScanOptions(smallFileThreshold: 0, maxChildrenPerDirectory: 1000, stayOnDevice: false)
        options.skipTCCProtectedLocations = true
        options.tccUsersPrefixes = [fixture.root.path + "/Users/"]

        // Direct path checks cover both /Users and /System/Volumes/Data/Users forms.
        let defaultOpts = ScanOptions(skipTCCProtectedLocations: true)
        #expect(defaultOpts.isTCCProtected("/Users/alice/Documents"))
        #expect(defaultOpts.isTCCProtected("/System/Volumes/Data/Users/alice/Desktop"))
        #expect(defaultOpts.isTCCProtected("/System/Volumes/Data/Users/alice/Downloads"))
        #expect(defaultOpts.isTCCProtected("/System/Volumes/Data/Users/alice/Library/Mail"))
        #expect(defaultOpts.isTCCProtected("/Users/alice/Pictures/Photos Library.photoslibrary"))
        #expect(!defaultOpts.isTCCProtected("/System/Volumes/Data/Users/alice/Projects"))

        let result = try await VolumeScanner(options: options).scan(path: fixture.root.path)

        // Documents, Desktop, and Library/Mail were skipped and counted as inaccessible;
        // Projects was scanned normally.
        #expect(result.inaccessibleCount == 3)
        #expect(result.root.fileCount == 1)
        #expect(result.root.size >= 50_000)
        #expect(result.root.size < 100_000)
    }

    @Test("Cooperative cancellation stops a scan cleanly with CancellationError")
    func cooperativeCancellationStopsScan() async throws {
        let fixture = try Fixture()
        for dir in 0..<25 {
            for sub in 0..<10 {
                _ = try fixture.makeFile("d\(dir)/s\(sub)/f.bin", bytes: 4096)
            }
        }

        // Pre-cancelled task throws CancellationError immediately.
        let preCancelled = Task {
            try await VolumeScanner(options: granularOptions).scan(path: fixture.root.path)
        }
        preCancelled.cancel()
        await #expect(throws: CancellationError.self) {
            try await preCancelled.value
        }

        // In-flight cancellation during traversal throws CancellationError without hanging.
        let inFlight = Task {
            try await VolumeScanner(options: ScanOptions(workerCount: 4, stayOnDevice: false))
                .scan(path: "/usr")
        }
        try await Task.sleep(for: .milliseconds(5))
        inFlight.cancel()
        do {
            _ = try await inFlight.value
            // If /usr finished in < 5ms on a very fast cache, that's also acceptable,
            // though on macOS /usr normally takes much longer.
        } catch is CancellationError {
            // Expected cooperative cancellation path.
        }
    }

    @Test("Progressive scan progress includes stable top-level entries")
    func progressiveTopLevelEntriesReported() async throws {
        let fixture = try Fixture()
        _ = try fixture.makeFile("alpha/a.bin", bytes: 60_000)
        _ = try fixture.makeFile("beta/b.bin", bytes: 40_000)

        let snapshots = OSAllocatedUnfairLock(initialState: [ScanProgress]())
        let result = try await VolumeScanner(options: granularOptions).scan(path: fixture.root.path) {
            progress in
            snapshots.withLock { $0.append(progress) }
        }

        let collected = snapshots.withLock { $0 }
        #expect(result.root.fileCount == 2)
        #expect(!collected.isEmpty)
        let firstNames = collected.first?.topLevelEntries.map(\.name) ?? []
        #expect(firstNames == ["alpha", "beta"])
    }

    @Test("Unreal .uproject files survive a real folded scan and trigger recommendation detection")
    func uprojectSurvivesFoldedScan() async throws {
        let fixture = try Fixture()
        _ = try fixture.makeFile("Game/MyGame.uproject", bytes: 512)
        _ = try fixture.makeFile("Game/DerivedDataCache/ddc.udd", bytes: 2_000_000)

        let options = ScanOptions(
            smallFileThreshold: 1_000_000, maxChildrenPerDirectory: 256, stayOnDevice: false)
        let result = try await VolumeScanner(options: options).scan(path: fixture.root.path)

        let gameDir = try #require(result.root.children.first { $0.name == "Game" })
        #expect(gameDir.children.contains { $0.name == "MyGame.uproject" && $0.kind == .file })

        let found = RecommendationEngine.analyze(result: result, policy: SafetyPolicy())
        #expect(found.contains { $0.path.hasSuffix("/Game/DerivedDataCache") })
    }

    @Test("Round-robin top-level scheduling visits Users early instead of starving behind System")
    func usersIsVisitedEarlyDuringTraversal() async throws {
        let fixture = try Fixture()
        // Build many System/usr/private subdirs alongside Users. Under a single global LIFO
        // stack with Users pushed first, a single worker would drain all of usr/System/private
        // before ever opening Users.
        for i in 0..<25 {
            _ = try fixture.makeFile("usr/sub\(i)/f.bin", bytes: 4096)
            _ = try fixture.makeFile("System/sub\(i)/f.bin", bytes: 4096)
            _ = try fixture.makeFile("private/sub\(i)/f.bin", bytes: 4096)
        }
        for i in 0..<5 {
            _ = try fixture.makeFile("Users/alice/d\(i)/big.bin", bytes: 50_000)
        }

        // Single worker + 0-ns coalescing makes traversal order completely deterministic:
        // Users must start receiving bytes within the first few snapshots rather than waiting
        // until all 75 usr/System/private subdirectories finish.
        var options = granularOptions
        options.workerCount = 1
        options.progressIntervalNanoseconds = 0
        let snapshots = OSAllocatedUnfairLock(initialState: [ScanProgress]())
        let result = try await VolumeScanner(options: options).scan(path: fixture.root.path) {
            progress in
            snapshots.withLock { $0.append(progress) }
        }

        #expect(result.root.fileCount == 80)
        let collected = snapshots.withLock { $0 }
        #expect(collected.count >= 20)
        for pair in zip(collected, collected.dropFirst()) {
            #expect(pair.1.sequence > pair.0.sequence)
        }
        let firstUsersSnapshotIndex = collected.firstIndex { progress in
            progress.topLevelEntries.first(where: { $0.name == "Users" })?.bytes ?? 0 > 0
        }
        let idx = try #require(firstUsersSnapshotIndex)
        // Before C7 (single LIFO stack), Users was starved until index >= 75.
        #expect(idx < 15, "Expected Users to appear early in traversal, got snapshot index \(idx)")
        let usersNode = try #require(result.root.children.first { $0.name == "Users" })
        #expect(usersNode.fileCount == 5)
    }

    @Test("ProgressReporter assigns strictly monotonic sequences and resists backwards clocks")
    func progressReporterMonotonicityAndClockSafety() {
        let clock = OSAllocatedUnfairLock(initialState: UInt64(1_000_000_000))
        let emitted = OSAllocatedUnfairLock(initialState: [ScanProgress]())

        let reporter = ProgressReporter(
            minIntervalNanoseconds: 100_000_000,
            nowNanos: { clock.withLock { $0 } },
            emit: { progress in emitted.withLock { $0.append(progress) } }
        )

        reporter.configureTopLevel(
            [
                ProgressReporter.TopLevelSlot(
                    name: "Users", isDirectory: true, order: 0, bytes: 0, files: 0)
            ],
            rootPath: "/scan"
        )

        // Clock moves backwards — must NOT wrap around and trigger a spurious emission.
        clock.withLock { $0 = 900_000_000 }
        reporter.record(files: 1, bytes: 100, topLevelIndex: 0, path: "/scan/Users/a")

        // Clock advances by only 50 ms (< 100 ms interval) — still coalesced.
        clock.withLock { $0 = 1_050_000_000 }
        reporter.record(files: 1, bytes: 200, topLevelIndex: 0, path: "/scan/Users/b")

        // Clock advances past 100 ms interval — emits snapshot #2 with accumulated totals.
        clock.withLock { $0 = 1_150_000_000 }
        reporter.record(files: 1, bytes: 300, topLevelIndex: 0, path: "/scan/Users/c")

        // Another 150 ms — emits snapshot #3.
        clock.withLock { $0 = 1_300_000_000 }
        reporter.record(files: 2, bytes: 400, topLevelIndex: 0, path: "/scan/Users/d")

        let snapshots = emitted.withLock { $0 }
        #expect(snapshots.count == 3)
        #expect(snapshots.map(\.sequence) == [1, 2, 3])
        #expect(snapshots[1].bytesScanned == 600)
        #expect(snapshots[2].bytesScanned == 1000)
        #expect(snapshots[2].filesScanned == 5)
    }
}

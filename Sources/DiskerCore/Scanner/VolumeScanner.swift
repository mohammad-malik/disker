import Foundation
import os
import Synchronization

/// Recursive volume scanner built on `getattrlistbulk(2)`.
///
/// Traversal runs on an explicit pool of worker threads pulling from one shared stack of
/// directories, each reusing a single 64 KB bulk-read buffer. Small single-link files are
/// folded directly without allocating `String`, `Date`, or `FileNode` objects, and
/// `FileNode.directory` assembly + sorting happens completely outside the global queue lock.
public struct VolumeScanner: Sendable {
    public let options: ScanOptions

    private static let perfLog = Logger(subsystem: "dev.disker.Disker", category: "Performance")
    private static let signposter = OSSignposter(logger: perfLog)

    public init(options: ScanOptions = ScanOptions()) {
        self.options = options
    }

    public enum ScanError: Error, LocalizedError {
        case rootUnreadable(path: String, errno: Int32)

        public var errorDescription: String? {
            switch self {
            case .rootUnreadable(let path, let code):
                return "Could not read \(path): \(String(cString: strerror(code)))"
            }
        }
    }

    public func scan(
        path: String,
        onProgress: @escaping @Sendable (ScanProgress) -> Void = { _ in }
    ) async throws -> ScanResult {
        try Task.checkCancellation()
        let options = self.options
        let queue = TraversalQueue()
        let cancellation = ScanCancellation(queue: queue)

        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                // Blocking syscalls belong off the cooperative pool — occupying its threads
                // for the length of a full-volume walk would starve everything else.
                DispatchQueue.global(qos: .userInitiated).async {
                    do {
                        let result = try Self.performScan(
                            path: path,
                            options: options,
                            queue: queue,
                            cancellation: cancellation,
                            onProgress: onProgress
                        )
                        continuation.resume(returning: result)
                    } catch {
                        continuation.resume(throwing: error)
                    }
                }
            }
        } onCancel: {
            cancellation.cancel()
        }
    }

    private static func performScan(
        path: String,
        options: ScanOptions,
        queue: TraversalQueue,
        cancellation: ScanCancellation,
        onProgress: @escaping @Sendable (ScanProgress) -> Void
    ) throws -> ScanResult {
        if cancellation.isCancelled { throw CancellationError() }

        let signpostID = signposter.makeSignpostID()
        let signpostState = signposter.beginInterval("VolumeScan", id: signpostID, "\(path, privacy: .public)")
        defer { signposter.endInterval("VolumeScan", signpostState) }

        let started = Date()
        let rootPath = (path as NSString).standardizingPath

        var rootStat = stat()
        guard lstat(rootPath, &rootStat) == 0 else {
            throw ScanError.rootUnreadable(path: rootPath, errno: errno)
        }

        // Firmlinks and mount points, resolved once. See VolumeBoundaries for why the
        // conventional st_dev comparison cannot do this job on APFS volume groups.
        let boundaries =
            options.stayOnDevice
            ? VolumeBoundaries(scanRoot: rootPath) : VolumeBoundaries(explicit: [])

        let context = ScanContext(
            options: options,
            excludedPaths: options.normalizedExcludedPaths(),
            boundaries: boundaries,
            registry: InodeRegistry(),
            reporter: ProgressReporter(
                minIntervalNanoseconds: options.progressIntervalNanoseconds,
                emit: onProgress
            ),
            queue: queue,
            cancellation: cancellation
        )

        let rootName = (rootPath as NSString).lastPathComponent
        let rootTask = DirectoryTask(
            name: rootName.isEmpty ? rootPath : rootName,
            path: rootPath,
            accessTime: nil,
            parent: nil,
            topLevelIndex: -1
        )

        // Read the root up front rather than handing it to a worker, so an unreadable root
        // is reported as an error instead of silently becoming an empty scan, and so we can
        // assign deterministic top-level progress slots before any worker starts.
        let rootBuffer = BulkDirectoryReader.allocateBuffer()
        defer { rootBuffer.deallocate() }
        try expandRoot(task: rootTask, buffer: rootBuffer, context: context)

        if cancellation.isCancelled { throw CancellationError() }

        queue.run(workerCount: options.workerCount) { task, workerBuffer in
            process(task: task, buffer: workerBuffer, context: context)
        }

        if cancellation.isCancelled { throw CancellationError() }

        // Set by the worker that finalised the root, or by `expandRoot` above if the root had
        // no traversable subdirectories at all.
        guard let root = rootTask.finishedNode else {
            throw ScanError.rootUnreadable(path: rootPath, errno: EIO)
        }

        let duration = Date().timeIntervalSince(started)
        let inaccessibleCount = context.inaccessibleCount
        perfLog.info(
            "VolumeScan complete path=\(rootPath, privacy: .public) files=\(root.fileCount) bytes=\(root.size) inaccessible=\(inaccessibleCount) duration_ms=\(Int(duration * 1000))"
        )

        if ProcessInfo.processInfo.environment["DISKER_SCAN_STATS"] == "1" {
            let stats = queue.statistics
            let line =
                "  workers \(options.workerCount), directories \(stats.processed), "
                + "peak queue depth \(stats.peakDepth), progress callbacks \(context.reporter.emissionCount)\n"
            FileHandle.standardError.write(Data(line.utf8))
        }

        return ScanResult(
            root: root,
            rootPath: rootPath,
            duration: duration,
            inaccessibleCount: inaccessibleCount,
            deduplicatedBytes: context.registry.deduplicatedBytes
        )
    }

    /// Emits `OPEN`/`DONE` around every directory read when `DISKER_TRACE_OPENS=1`.
    private static let tracesOpens =
        ProcessInfo.processInfo.environment["DISKER_TRACE_OPENS"] == "1"

    /// Reports each unreadable directory and why, when `DISKER_SCAN_STATS=1`.
    private static let reportsFailures =
        ProcessInfo.processInfo.environment["DISKER_SCAN_STATS"] == "1"

    /// Stable priority order for top-level locations on the boot data volume so progressive
    /// wedges and sidebar entries never jump around while scanning.
    private static func stableTopLevelRank(for name: String) -> Int {
        switch name {
        case "Users": return 0
        case "Applications": return 1
        case "Library": return 2
        case "opt": return 3
        case "private": return 4
        case "System": return 5
        case "usr": return 6
        default: return 100
        }
    }

    /// Reads the root directory, registers stable top-level progress slots, and kicks off
    /// the work queue.
    private static func expandRoot(
        task: DirectoryTask,
        buffer: UnsafeMutableRawPointer,
        context: ScanContext
    ) throws {
        var retainedLeaves: [FileNode] = []
        var foldedSize: UInt64 = 0
        var foldedCount = 0
        var flags: FileNode.Flags = []

        struct PendingSubdir {
            let name: String
            let path: String
            let accessTime: Date?
        }
        var pendingSubdirs: [PendingSubdir] = []
        var topLevelFileSlots: [(name: String, bytes: UInt64, files: Int)] = []

        let threshold = context.options.smallFileThreshold

        let status: BulkDirectoryReader.ReadStatus
        do {
            status = try BulkDirectoryReader.read(
                path: task.path,
                buffer: buffer,
                isCancelled: { context.cancellation.isCancelled }
            ) { raw in
                guard raw.isDirectory else {
                    let result = consumeNonDirectory(raw: raw, threshold: threshold, context: context)
                    if let node = result.retainedNode {
                        retainedLeaves.append(node)
                        topLevelFileSlots.append((name: node.name, bytes: node.size, files: 1))
                    } else {
                        foldedSize &+= result.bytes
                        foldedCount += 1
                    }
                    return
                }

                let name = raw.makeName()
                let childPath = task.path == "/" ? "/\(name)" : "\(task.path)/\(name)"
                if context.excludedPaths.contains(childPath) { return }

                if context.boundaries.isBoundary(childPath) {
                    retainedLeaves.append(
                        FileNode(
                            name: name, size: 0, kind: .directory,
                            flags: .crossedDevice, fileCount: 0))
                    return
                }

                if context.options.skipTCCProtectedLocations
                    && context.options.isTCCProtected(childPath)
                {
                    context.recordInaccessible()
                    retainedLeaves.append(
                        FileNode(
                            name: name, size: 0, kind: .directory,
                            flags: .inaccessible, fileCount: 0))
                    return
                }

                pendingSubdirs.append(
                    PendingSubdir(name: name, path: childPath, accessTime: raw.makeAccessTime()))
            }
        } catch BulkDirectoryReader.ReadError.cannotOpen(let code) {
            throw ScanError.rootUnreadable(path: task.path, errno: code)
        }

        if status == .cancelled { throw CancellationError() }
        if case .partialError = status {
            flags.insert(.inaccessible)
            context.recordInaccessible()
        }

        // Assign deterministic slot ordering once at scan start so progressive updates never
        // reorder top-level wedges or sidebar rows mid-scan.
        pendingSubdirs.sort { lhs, rhs in
            let lRank = stableTopLevelRank(for: lhs.name)
            let rRank = stableTopLevelRank(for: rhs.name)
            if lRank != rRank { return lRank < rRank }
            return lhs.name.localizedCaseInsensitiveCompare(rhs.name) == .orderedAscending
        }

        var slots: [ProgressReporter.TopLevelSlot] = []
        slots.reserveCapacity(pendingSubdirs.count + topLevelFileSlots.count + (foldedCount > 0 ? 1 : 0))

        var subdirectories: [DirectoryTask] = []
        subdirectories.reserveCapacity(pendingSubdirs.count)
        for (index, subdir) in pendingSubdirs.enumerated() {
            slots.append(
                ProgressReporter.TopLevelSlot(
                    name: subdir.name,
                    isDirectory: true,
                    order: index,
                    bytes: 0,
                    files: 0
                )
            )
            subdirectories.append(
                DirectoryTask(
                    name: subdir.name,
                    path: subdir.path,
                    accessTime: subdir.accessTime,
                    parent: task,
                    topLevelIndex: index
                )
            )
        }

        var nextOrder = pendingSubdirs.count
        for fileSlot in topLevelFileSlots.sorted(by: { $0.bytes > $1.bytes }) {
            slots.append(
                ProgressReporter.TopLevelSlot(
                    name: fileSlot.name,
                    isDirectory: false,
                    order: nextOrder,
                    bytes: fileSlot.bytes,
                    files: fileSlot.files
                )
            )
            nextOrder += 1
        }
        if foldedCount > 0 {
            slots.append(
                ProgressReporter.TopLevelSlot(
                    name: "\(foldedCount) smaller items",
                    isDirectory: false,
                    order: nextOrder,
                    bytes: foldedSize,
                    files: foldedCount
                )
            )
        }

        context.reporter.configureTopLevel(slots, rootPath: task.path)

        if subdirectories.isEmpty {
            let node = FileNode.directory(
                name: task.name,
                rawChildren: retainedLeaves,
                foldedSize: foldedSize,
                foldedCount: foldedCount,
                options: context.options,
                flags: flags,
                accessTime: task.accessTime
            )
            context.queue.completeLeaf(task: task, node: node, options: context.options)
        } else {
            context.queue.configureBuckets(count: subdirectories.count)
            context.queue.expandInternal(
                task: task,
                leaves: retainedLeaves,
                foldedSize: foldedSize,
                foldedCount: foldedCount,
                subdirectories: subdirectories,
                flags: flags
            )
        }
    }

    /// Reads one directory using the worker's reusable buffer and hands its contents back
    /// to the queue. All `FileNode` construction and sorting happens outside the queue lock.
    private static func process(
        task: DirectoryTask,
        buffer: UnsafeMutableRawPointer,
        context: ScanContext
    ) {
        if context.cancellation.isCancelled { return }

        if tracesOpens {
            FileHandle.standardError.write(Data("OPEN \(task.path)\n".utf8))
        }
        defer {
            if tracesOpens {
                FileHandle.standardError.write(Data("DONE \(task.path)\n".utf8))
            }
        }

        var retainedLeaves: [FileNode] = []
        var subdirectories: [DirectoryTask] = []
        var foldedSize: UInt64 = 0
        var foldedCount = 0
        var directFileCount = 0
        var directBytes: UInt64 = 0
        var flags: FileNode.Flags = []

        let threshold = context.options.smallFileThreshold
        let skipTCC = context.options.skipTCCProtectedLocations

        let status: BulkDirectoryReader.ReadStatus
        do {
            status = try BulkDirectoryReader.read(
                path: task.path,
                buffer: buffer,
                isCancelled: { context.cancellation.isCancelled }
            ) { raw in
                guard raw.isDirectory else {
                    let result = consumeNonDirectory(raw: raw, threshold: threshold, context: context)
                    directFileCount += 1
                    directBytes &+= result.bytes
                    if let node = result.retainedNode {
                        retainedLeaves.append(node)
                    } else {
                        foldedSize &+= result.bytes
                        foldedCount += 1
                    }
                    return
                }

                let name = raw.makeName()
                let childPath = task.path == "/" ? "/\(name)" : "\(task.path)/\(name)"
                if context.excludedPaths.contains(childPath) { return }

                // A firmlink or mount point. Descending would either double-count (every
                // firmlink under `/` mirrors content that also lives on the data volume) or
                // stall on a remote share. Reported as a zero-size node so the location stays
                // visible.
                if context.boundaries.isBoundary(childPath) {
                    retainedLeaves.append(
                        FileNode(
                            name: name, size: 0, kind: .directory,
                            flags: .crossedDevice, fileCount: 0))
                    return
                }

                // Skip TCC-protected locations without calling open(2) when Full Disk Access
                // is absent, avoiding blocking macOS permission prompts.
                if skipTCC && context.options.isTCCProtected(childPath) {
                    context.recordInaccessible()
                    retainedLeaves.append(
                        FileNode(
                            name: name, size: 0, kind: .directory,
                            flags: .inaccessible, fileCount: 0))
                    return
                }

                subdirectories.append(
                    DirectoryTask(
                        name: name,
                        path: childPath,
                        accessTime: raw.makeAccessTime(),
                        parent: task,
                        topLevelIndex: task.topLevelIndex
                    )
                )
            }
        } catch {
            // Almost always a missing Full Disk Access grant. Record it and keep going —
            // a partial map with an honest warning beats aborting the whole scan.
            if reportsFailures {
                var code: Int32 = 0
                if case BulkDirectoryReader.ReadError.cannotOpen(let number) = error {
                    code = number
                }
                let reason = String(cString: strerror(code))
                FileHandle.standardError.write(
                    Data("  UNREADABLE errno=\(code) \(reason) \(task.path)\n".utf8))
            }
            context.recordInaccessible()
            let inaccessibleNode = FileNode(
                name: task.name,
                size: 0,
                kind: .directory,
                flags: .inaccessible,
                children: [],
                fileCount: 0,
                accessTime: task.accessTime
            )
            context.queue.completeLeaf(
                task: task, node: inaccessibleNode, options: context.options)
            return
        }

        if status == .cancelled || context.cancellation.isCancelled { return }

        if case .partialError(let code) = status {
            if reportsFailures {
                let reason = String(cString: strerror(code))
                FileHandle.standardError.write(
                    Data("  PARTIAL_READ errno=\(code) \(reason) \(task.path)\n".utf8))
            }
            flags.insert(.inaccessible)
            context.recordInaccessible()
        }

        if directFileCount > 0 {
            context.reporter.record(
                files: directFileCount,
                bytes: directBytes,
                topLevelIndex: task.topLevelIndex,
                path: task.path
            )
        }

        if subdirectories.isEmpty {
            // Fast path (~80% of all directories): build and sort the finished FileNode
            // completely outside the global queue lock.
            let node = FileNode.directory(
                name: task.name,
                rawChildren: retainedLeaves,
                foldedSize: foldedSize,
                foldedCount: foldedCount,
                options: context.options,
                flags: flags,
                accessTime: task.accessTime
            )
            context.queue.completeLeaf(task: task, node: node, options: context.options)
        } else {
            context.queue.expandInternal(
                task: task,
                leaves: retainedLeaves,
                foldedSize: foldedSize,
                foldedCount: foldedCount,
                subdirectories: subdirectories,
                flags: flags
            )
        }
    }

    /// Processes a non-directory entry. Small files below `threshold` are folded inline with
    /// zero `String`, `Date`, or `FileNode` allocation (except `.uproject` markers needed by
    /// Unreal project detection).
    private static func consumeNonDirectory(
        raw: RawBulkEntry,
        threshold: UInt64,
        context: ScanContext
    ) -> (bytes: UInt64, retainedNode: FileNode?) {
        var size = raw.allocatedSize
        var flags: FileNode.Flags = []

        if raw.linkCount > 1 {
            let isFirstClaim = context.registry.claim(
                device: raw.deviceID, fileID: raw.fileID, size: size)
            if !isFirstClaim {
                // Already counted elsewhere. Contribute zero bytes so totals stay honest.
                size = 0
                flags.insert(.deduplicated)
            }
        }

        // Fast path: fold small files without allocating String/Date/FileNode.
        // `.uproject` files are retained so Unreal project detection sees them even when small.
        if size < threshold && !raw.hasSuffix(".uproject") {
            return (bytes: size, retainedNode: nil)
        }

        let node = FileNode(
            name: raw.makeName(),
            size: size,
            kind: raw.isSymlink ? .symlink : .file,
            flags: flags,
            fileCount: 1,
            accessTime: raw.makeAccessTime()
        )
        return (bytes: size, retainedNode: node)
    }
}

/// Lock-free cooperative cancellation token shared by all scanner workers.
///
/// Uses an `Atomic<Bool>` so reading `isCancelled` on every directory stays a plain shared
/// cache-line load with zero cross-core lock contention.
private final class ScanCancellation: Sendable {
    private let cancelled = Atomic<Bool>(false)
    private let queue: TraversalQueue

    init(queue: TraversalQueue) {
        self.queue = queue
    }

    var isCancelled: Bool {
        cancelled.load(ordering: .relaxed)
    }

    func cancel() {
        let (exchanged, _) = cancelled.compareExchange(
            expected: false, desired: true, ordering: .acquiringAndReleasing)
        if exchanged {
            queue.cancel()
        }
    }
}

/// Immutable state shared by every worker.
private final class ScanContext: @unchecked Sendable {
    let options: ScanOptions
    let excludedPaths: Set<String>
    let boundaries: VolumeBoundaries
    let registry: InodeRegistry
    let reporter: ProgressReporter
    let queue: TraversalQueue
    let cancellation: ScanCancellation
    private let inaccessibleLock = OSAllocatedUnfairLock(initialState: 0)

    init(
        options: ScanOptions,
        excludedPaths: Set<String>,
        boundaries: VolumeBoundaries,
        registry: InodeRegistry,
        reporter: ProgressReporter,
        queue: TraversalQueue,
        cancellation: ScanCancellation
    ) {
        self.options = options
        self.excludedPaths = excludedPaths
        self.boundaries = boundaries
        self.registry = registry
        self.reporter = reporter
        self.queue = queue
        self.cancellation = cancellation
    }

    func recordInaccessible() {
        inaccessibleLock.withLock { $0 += 1 }
    }

    var inaccessibleCount: Int {
        inaccessibleLock.withLock { $0 }
    }
}

/// One directory awaiting traversal, and the partial node being assembled for it.
///
/// Mutable fields are touched only under `TraversalQueue`'s lock until `outstanding` hits
/// zero, at which point the single completing worker detaches them and builds the immutable
/// `FileNode` outside the lock.
private final class DirectoryTask: @unchecked Sendable {
    let name: String
    let path: String
    let accessTime: Date?
    let parent: DirectoryTask?
    let topLevelIndex: Int

    var children: [FileNode] = []
    var foldedSize: UInt64 = 0
    var foldedCount = 0
    var outstanding = 0
    var expanded = false
    var flags: FileNode.Flags = []
    var finishedNode: FileNode?

    init(
        name: String,
        path: String,
        accessTime: Date?,
        parent: DirectoryTask?,
        topLevelIndex: Int
    ) {
        self.name = name
        self.path = path
        self.accessTime = accessTime
        self.parent = parent
        self.topLevelIndex = topLevelIndex
    }
}

/// Per-top-level LIFO stacks drained in round-robin order by the worker pool.
///
/// Using a LIFO stack *per top-level subtree* keeps workers depth-first inside each subtree
/// (good cache locality and low peak memory) while round-robin across buckets prevents deep
/// system trees (`usr`, `System`, `private`) from burying `Users` and `Applications` at the
/// bottom of a single global stack. All `FileNode.directory` construction and sorting runs
/// outside `condition`'s lock so workers never stall behind a sibling's sort.
private final class TraversalQueue: @unchecked Sendable {
    private static let maxBuckets = 32

    private let condition = NSCondition()
    private var buckets: [[DirectoryTask]] = [[]]
    private var nextBucketCursor = 0
    private var totalQueued = 0
    private var complete = false
    private var cancelled = false
    private var processed = 0
    private var peakDepth = 0

    /// Allocates one LIFO bucket per top-level subtree (capped at `maxBuckets`) before the
    /// root expands.
    func configureBuckets(count: Int) {
        condition.lock()
        let bucketCount = max(1, min(count, Self.maxBuckets))
        buckets = Array(repeating: [], count: bucketCount)
        nextBucketCursor = 0
        totalQueued = 0
        condition.unlock()
    }

    private func bucketIndex(for topLevelIndex: Int) -> Int {
        guard topLevelIndex >= 0 else { return 0 }
        return min(topLevelIndex, buckets.count - 1)
    }

    /// Runs `body` on `workerCount` threads until the root directory is assembled or cancelled.
    /// Each worker owns one 64 KB `getattrlistbulk` buffer reused across every directory it reads.
    func run(
        workerCount: Int,
        body: @escaping @Sendable (DirectoryTask, UnsafeMutableRawPointer) -> Void
    ) {
        condition.lock()
        let alreadyDone = complete || cancelled
        condition.unlock()
        guard !alreadyDone else { return }

        let group = DispatchGroup()
        for _ in 0..<max(1, workerCount) {
            DispatchQueue.global(qos: .userInitiated).async(group: group) { [self] in
                let workerBuffer = BulkDirectoryReader.allocateBuffer()
                defer { workerBuffer.deallocate() }
                while let task = nextTask() {
                    body(task, workerBuffer)
                }
            }
        }
        group.wait()
    }

    func cancel() {
        condition.lock()
        cancelled = true
        for index in buckets.indices {
            buckets[index].removeAll(keepingCapacity: false)
        }
        totalQueued = 0
        condition.broadcast()
        condition.unlock()
    }

    private func nextTask() -> DirectoryTask? {
        condition.lock()
        defer { condition.unlock() }
        while true {
            if complete || cancelled { return nil }
            if totalQueued > 0 {
                let count = buckets.count
                for offset in 0..<count {
                    let index = (nextBucketCursor + offset) % count
                    if let task = buckets[index].popLast() {
                        nextBucketCursor = (index + 1) % count
                        totalQueued -= 1
                        processed += 1
                        return task
                    }
                }
            }
            condition.wait()
        }
    }

    /// Registers an internal directory's leaves and pushes its subdirectories onto the
    /// appropriate top-level bucket. Because `subdirectories` is non-empty, `task` cannot
    /// finalize yet — no sorting runs here.
    func expandInternal(
        task: DirectoryTask,
        leaves: [FileNode],
        foldedSize: UInt64,
        foldedCount: Int,
        subdirectories: [DirectoryTask],
        flags: FileNode.Flags
    ) {
        condition.lock()
        guard !cancelled else {
            condition.unlock()
            return
        }
        if !leaves.isEmpty {
            task.children.append(contentsOf: leaves)
        }
        task.foldedSize &+= foldedSize
        task.foldedCount += foldedCount
        task.flags.formUnion(flags)
        task.expanded = true
        task.outstanding += subdirectories.count

        if task.parent == nil {
            // Root expansion: place each top-level directory in its own bucket, reversing
            // so any entries sharing the final overflow bucket still pop in priority order.
            for subdir in subdirectories.reversed() {
                buckets[bucketIndex(for: subdir.topLevelIndex)].append(subdir)
            }
        } else {
            let index = bucketIndex(for: task.topLevelIndex)
            buckets[index].append(contentsOf: subdirectories)
        }
        totalQueued += subdirectories.count
        peakDepth = max(peakDepth, totalQueued)
        condition.broadcast()
        condition.unlock()
    }

    /// Attaches a finished `FileNode` to its parent and climbs upward, building each newly
    /// completed ancestor's `FileNode` **outside** the queue lock.
    func completeLeaf(task: DirectoryTask, node: FileNode, options: ScanOptions) {
        var currentTask = task
        var finishedNode = node

        while true {
            var readyToBuild: (
                task: DirectoryTask,
                children: [FileNode],
                foldedSize: UInt64,
                foldedCount: Int,
                flags: FileNode.Flags
            )?

            condition.lock()
            if cancelled {
                condition.unlock()
                return
            }

            guard let parent = currentTask.parent else {
                currentTask.finishedNode = finishedNode
                complete = true
                condition.broadcast()
                condition.unlock()
                return
            }

            parent.children.append(finishedNode)
            parent.outstanding -= 1

            if parent.expanded && parent.outstanding == 0 {
                // This worker owns finalisation of `parent`. Detach its child array under the
                // lock so the sort and node construction run completely lock-free.
                readyToBuild = (
                    task: parent,
                    children: parent.children,
                    foldedSize: parent.foldedSize,
                    foldedCount: parent.foldedCount,
                    flags: parent.flags
                )
                parent.children = []
            }
            condition.unlock()

            guard let build = readyToBuild else { return }

            finishedNode = FileNode.directory(
                name: build.task.name,
                rawChildren: build.children,
                foldedSize: build.foldedSize,
                foldedCount: build.foldedCount,
                options: options,
                flags: build.flags,
                accessTime: build.task.accessTime
            )
            currentTask = build.task
        }
    }

    var statistics: (processed: Int, peakDepth: Int) {
        condition.lock()
        defer { condition.unlock() }
        return (processed, peakDepth)
    }
}

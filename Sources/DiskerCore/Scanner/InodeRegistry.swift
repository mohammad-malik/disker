import Darwin
import Foundation

/// Tracks inodes already counted, so hardlinks and APFS clones are charged exactly once.
///
/// Without this, a Time Machine local snapshot or a cloned VM image can appear to occupy
/// several times the space it really does, and the reported total exceeds the size of the disk.
///
/// Only entries with `linkCount > 1` are registered. Single-linked files — the overwhelming
/// majority — never touch the lock, keeping contention negligible even with several workers.
///
/// Which path "owns" a shared inode depends on traversal order and is therefore not
/// deterministic between runs. The total is unaffected; only the attribution of shared bytes
/// to one sibling rather than another can shift.
final class InodeRegistry: @unchecked Sendable {
    private struct Key: Hashable {
        let device: Int32
        let fileID: UInt64
    }

    private var claimed: Set<Key> = []
    private var deduplicated: UInt64 = 0
    private let lock = NSLock()

    /// Returns `true` if the caller should count `size`, `false` if another path already has.
    func claim(device: Int32, fileID: UInt64, size: UInt64) -> Bool {
        let key = Key(device: device, fileID: fileID)
        lock.lock()
        defer { lock.unlock() }
        if claimed.insert(key).inserted {
            return true
        }
        deduplicated &+= size
        return false
    }

    var deduplicatedBytes: UInt64 {
        lock.lock()
        defer { lock.unlock() }
        return deduplicated
    }
}

/// Aggregates live counters and time-coalesces progress callbacks to ~5–10 Hz.
///
/// Reporting every N files fired over 100 times/second on fast NVMe drives, flooding the
/// main actor and starving SwiftUI layout. Time-coalescing keeps UI updates steady at ~8 Hz
/// while carrying per-top-level-folder byte counters for progressive chart streaming.
final class ProgressReporter: @unchecked Sendable {
    struct TopLevelSlot {
        let name: String
        let isDirectory: Bool
        let order: Int
        var bytes: UInt64
        var files: Int
    }

    private let lock = NSLock()
    private var files = 0
    private var bytes: UInt64 = 0
    private var slots: [TopLevelSlot] = []
    private var lastReportNanos: UInt64 = 0
    private var emittedCount = 0
    private var sequence: UInt64 = 0
    private let minIntervalNanos: UInt64
    private let nowNanos: @Sendable () -> UInt64
    private let emit: @Sendable (ScanProgress) -> Void

    /// Default interval is 125 ms (8 Hz), right in the 5–10 Hz sweet spot.
    init(
        minIntervalNanoseconds: UInt64 = 125_000_000,
        nowNanos: @escaping @Sendable () -> UInt64 = { clock_gettime_nsec_np(CLOCK_UPTIME_RAW) },
        emit: @escaping @Sendable (ScanProgress) -> Void
    ) {
        self.minIntervalNanos = minIntervalNanoseconds
        self.nowNanos = nowNanos
        self.emit = emit
    }

    /// Registers the scan root's top-level entries once before workers start.
    func configureTopLevel(_ initialSlots: [TopLevelSlot], rootPath: String) {
        var initialSnapshot: ScanProgress?
        lock.lock()
        slots = initialSlots
        for slot in initialSlots {
            files += slot.files
            bytes &+= slot.bytes
        }
        if !initialSlots.isEmpty {
            lastReportNanos = nowNanos()
            emittedCount += 1
            sequence += 1
            initialSnapshot = makeSnapshotLocked(path: rootPath, sequence: sequence)
        }
        lock.unlock()

        if let initialSnapshot { emit(initialSnapshot) }
    }

    func record(files newFiles: Int, bytes newBytes: UInt64, topLevelIndex: Int, path: String) {
        var snapshot: ScanProgress?
        lock.lock()
        files += newFiles
        bytes &+= newBytes
        if topLevelIndex >= 0 && topLevelIndex < slots.count {
            slots[topLevelIndex].bytes &+= newBytes
            slots[topLevelIndex].files += newFiles
        }
        // Sample the clock inside the lock so two workers cannot race on `lastReportNanos`
        // and compare without wrapping subtraction.
        let now = nowNanos()
        if lastReportNanos == 0 || (now >= lastReportNanos && now - lastReportNanos >= minIntervalNanos) {
            lastReportNanos = now
            emittedCount += 1
            sequence += 1
            snapshot = makeSnapshotLocked(path: path, sequence: sequence)
        }
        lock.unlock()

        // Emitted outside the lock: the callback hops to the main actor, and holding a
        // lock across that would serialise every worker behind the UI.
        if let snapshot { emit(snapshot) }
    }

    private func makeSnapshotLocked(path: String, sequence: UInt64) -> ScanProgress {
        let entries = slots.map {
            TopLevelProgress(
                name: $0.name,
                bytes: $0.bytes,
                files: $0.files,
                isDirectory: $0.isDirectory,
                order: $0.order
            )
        }
        return ScanProgress(
            filesScanned: files,
            bytesScanned: bytes,
            currentPath: path,
            topLevelEntries: entries,
            sequence: sequence
        )
    }

    var totals: (files: Int, bytes: UInt64) {
        lock.lock()
        defer { lock.unlock() }
        return (files, bytes)
    }

    var emissionCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return emittedCount
    }
}

import Darwin
import Foundation
import Testing

@testable import DiskerCore

/// The runner Mole is launched through. `/bin/sh` stands in for Mole so nothing real runs.
@Suite("Mole process", .serialized)
struct MoleProcessTests {

    private func shell(_ script: String) -> MoleProcess {
        MoleProcess(
            executable: "/bin/sh", arguments: ["-c", script],
            environment: ["PATH": "/usr/bin:/bin"], workingDirectory: NSTemporaryDirectory())
    }

    @Test("Standard output, standard error and the exit status all come back")
    func capturesEverything() async throws {
        let output = try await shell("echo out; echo err >&2; exit 3").run()
        #expect(output.stdout == "out\n")
        #expect(output.stderr == "err\n")
        #expect(output.termination == .exited(3))
        #expect(!output.succeeded)
    }

    @Test("Standard input is empty, so Mole takes its non-interactive path")
    func stdinIsNotATerminal() async throws {
        let output = try await shell("if [ -t 0 ]; then echo tty; else echo pipe; fi; cat").run()
        #expect(output.stdout == "pipe\n")
    }

    /// The reason this runner exists. launchd starts apps with SIGTERM ignored, and an ignored
    /// signal survives exec, so Mole's timeouts could never kill a stuck helper.
    @Test("Signals ignored in Disker are reset to their defaults in Mole")
    func resetsSignalDispositions() async throws {
        let previous = signal(SIGTERM, SIG_IGN)
        defer { signal(SIGTERM, previous) }
        let output = try await shell("kill -TERM $$; echo survived").run()
        #expect(output.termination == .signaled(SIGTERM))
        #expect(!output.stdout.contains("survived"))
    }

    @Test("Lines are delivered as they arrive")
    func streamsLines() async throws {
        let collected = LineCollector()
        _ = try await shell("printf 'one\\ntwo\\nthree'").run { collected.add($0) }
        #expect(collected.lines == ["one", "two", "three"])
    }

    @Test("Stop interrupts the whole process group")
    func stopInterrupts() async throws {
        let process = shell("sleep 30 & wait")
        Task {
            try? await Task.sleep(for: .milliseconds(300))
            process.stop()
        }
        let started = Date()
        let output = try await process.run()
        #expect(output.wasStopped)
        #expect(Date().timeIntervalSince(started) < 10)
    }

    /// Stop pressed between creating the run and launching it. Signalling Mole a moment
    /// after it starts would still let it delete whatever it reached first.
    @Test("A Stop before launch means Mole never starts")
    func stopBeforeLaunch() async throws {
        let marker = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("mole-ran-\(UUID().uuidString)")
        let process = shell("trap '' INT TERM; touch '\(marker.path)'")
        process.stop()
        let output = try await process.run()
        #expect(output.termination == .notStarted)
        #expect(output.wasStopped)
        #expect(!output.succeeded)
        #expect(!FileManager.default.fileExists(atPath: marker.path))
    }

    @Test("A task cancelled before launch never starts Mole")
    func cancelledBeforeLaunch() async throws {
        let marker = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("mole-ran-\(UUID().uuidString)")
        let process = shell("trap '' INT TERM; touch '\(marker.path)'")
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await process.run()
        }
        let output = try await task.value
        #expect(output.termination == .notStarted)
        #expect(!FileManager.default.fileExists(atPath: marker.path))
    }
}

private final class LineCollector: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: [String] = []

    func add(_ line: String) {
        lock.lock()
        stored.append(line)
        lock.unlock()
    }

    var lines: [String] {
        lock.lock()
        defer { lock.unlock() }
        return stored
    }
}

@Suite("Full Disk Access")
struct FullDiskAccessTests {

    @Test("A readable probe means granted")
    func readableIsGranted() throws {
        let url = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("fda-\(UUID().uuidString)")
        try Data().write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        #expect(FullDiskAccess.status(probing: [url.path]) == .granted)
    }

    /// The bug this replaced: a missing probe file read as "granted", so the explanation never
    /// appeared on a Mac where that file does not exist.
    @Test("Missing probes mean unknown, never granted")
    func missingIsUnknown() {
        #expect(FullDiskAccess.status(probing: ["/nonexistent/\(UUID().uuidString)"]) == .unknown)
        #expect(FullDiskAccess.status(probing: []) == .unknown)
    }

    @Test("A missing probe falls through to the next one")
    func fallsThrough() throws {
        let url = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("fda-\(UUID().uuidString)")
        try Data().write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        #expect(FullDiskAccess.status(probing: ["/nonexistent/x", url.path]) == .granted)
    }
}

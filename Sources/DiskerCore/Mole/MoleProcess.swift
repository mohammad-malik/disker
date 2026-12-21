import Darwin
import Foundation

/// One run of the Mole binary: launched, read, waited on, and stoppable.
///
/// `posix_spawn` rather than `Process`, for one reason that cost real time. launchd starts GUI
/// applications with `SIGTERM` and friends set to `SIG_IGN`, and an *ignored* disposition
/// survives `exec` (only installed handlers are reset). `Process` hands that straight to the
/// child, so Mole's own `timeout` wrappers could never kill a stuck helper and `clean
/// --dry-run` took about two minutes from the app against about thirty seconds from a shell.
/// `POSIX_SPAWN_SETSIGDEF` resets every signal to its default and `POSIX_SPAWN_SETSIGMASK`
/// clears the blocked mask, which is what a shell gives it.
///
/// The child also gets its own process group, so Stop reaches the helpers Mole forks (`find`,
/// `du`, `brew`) and not just the shell script on top of them. Standard input is `/dev/null`:
/// every Mole command checks `[[ -t 0 ]]` and takes its non-interactive path when it is not a
/// terminal, which is what lets Disker run it without a terminal emulator at all.
public final class MoleProcess: @unchecked Sendable {

    public enum Termination: Sendable, Equatable {
        case exited(Int32)
        case signaled(Int32)
        /// Stop came before the launch, so Mole never started and nothing ran.
        case notStarted
    }

    public struct Output: Sendable {
        public let stdout: String
        public let stderr: String
        public let termination: Termination
        /// Whether Stop was pressed before it finished. A process that exits 0 after an
        /// interrupt still counts as stopped: Mole traps SIGINT and tidies up before exiting.
        public let wasStopped: Bool

        public var succeeded: Bool { termination == .exited(0) && !wasStopped }
    }

    public let executable: String
    public let arguments: [String]

    private let environment: [String: String]
    private let workingDirectory: String

    private let lock = NSLock()
    private var childPID: pid_t = 0
    private var hasExited = false
    private var stopRequested = false

    public init(
        executable: String,
        arguments: [String],
        environment: [String: String],
        workingDirectory: String
    ) {
        self.executable = executable
        self.arguments = arguments
        self.environment = environment
        self.workingDirectory = workingDirectory
    }

    /// Runs to completion. `onOutput` receives standard output a line at a time, as it arrives,
    /// on a background queue. Cancelling the calling task stops the process.
    public func run(onOutput: (@Sendable (String) -> Void)? = nil) async throws -> Output {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                DispatchQueue.global(qos: .utility).async {
                    do {
                        continuation.resume(returning: try self.runBlocking(onOutput: onOutput))
                    } catch {
                        continuation.resume(throwing: error)
                    }
                }
            }
        } onCancel: {
            self.stop()
        }
    }

    /// Interrupts the run, then escalates if Mole does not exit.
    ///
    /// SIGINT first, because Mole traps it and cleans up its temp files and sudo keepalive.
    /// SIGTERM three seconds later, SIGKILL three after that: a helper stuck in
    /// uninterruptible I/O should not leave the Stop button looking dead.
    public func stop() {
        lock.lock()
        stopRequested = true
        let pid = childPID
        let exited = hasExited
        lock.unlock()
        guard pid > 0, !exited else { return }

        signalGroup(SIGINT)
        DispatchQueue.global().asyncAfter(deadline: .now() + 3) { [self] in
            signalGroup(SIGTERM)
        }
        DispatchQueue.global().asyncAfter(deadline: .now() + 6) { [self] in
            signalGroup(SIGKILL)
        }
    }

    public var isStopping: Bool {
        lock.lock()
        defer { lock.unlock() }
        return stopRequested && !hasExited
    }

    /// Signals under the lock, so a pid that has already been reaped (and might be reused)
    /// is never signalled.
    private func signalGroup(_ signal: Int32) {
        lock.lock()
        defer { lock.unlock() }
        guard childPID > 0, !hasExited else { return }
        if killpg(childPID, signal) != 0 {
            kill(childPID, signal)
        }
    }

    public enum LaunchError: Error, LocalizedError {
        case spawn(Int32)
        case pipe(Int32)

        public var errorDescription: String? {
            switch self {
            case .spawn(let code): return "Couldn't start Mole (\(String(cString: strerror(code))))."
            case .pipe(let code): return "Couldn't connect to Mole (\(String(cString: strerror(code))))."
            }
        }
    }

    private func runBlocking(onOutput: (@Sendable (String) -> Void)?) throws -> Output {
        var outPipe: [Int32] = [0, 0]
        var errPipe: [Int32] = [0, 0]
        guard pipe(&outPipe) == 0 else { throw LaunchError.pipe(errno) }
        guard pipe(&errPipe) == 0 else {
            close(outPipe[0]); close(outPipe[1])
            throw LaunchError.pipe(errno)
        }

        var actions: posix_spawn_file_actions_t?
        posix_spawn_file_actions_init(&actions)
        defer { posix_spawn_file_actions_destroy(&actions) }
        posix_spawn_file_actions_addopen(&actions, 0, "/dev/null", O_RDONLY, 0)
        posix_spawn_file_actions_adddup2(&actions, outPipe[1], 1)
        posix_spawn_file_actions_adddup2(&actions, errPipe[1], 2)
        posix_spawn_file_actions_addchdir(&actions, workingDirectory)

        var attributes: posix_spawnattr_t?
        posix_spawnattr_init(&attributes)
        defer { posix_spawnattr_destroy(&attributes) }
        var allSignals = sigset_t()
        sigfillset(&allSignals)
        posix_spawnattr_setsigdefault(&attributes, &allSignals)
        var noSignals = sigset_t()
        sigemptyset(&noSignals)
        posix_spawnattr_setsigmask(&attributes, &noSignals)
        posix_spawnattr_setpgroup(&attributes, 0)
        // CLOEXEC_DEFAULT: only the three descriptors named above reach Mole, rather than
        // every file Disker happens to have open.
        let flags = POSIX_SPAWN_SETSIGDEF | POSIX_SPAWN_SETSIGMASK | POSIX_SPAWN_SETPGROUP
            | POSIX_SPAWN_CLOEXEC_DEFAULT
        posix_spawnattr_setflags(&attributes, Int16(flags))

        let argv = ([executable] + arguments).map { strdup($0) } + [nil]
        let envp = environment.map { strdup("\($0.key)=\($0.value)") } + [nil]
        defer {
            argv.forEach { free($0) }
            envp.forEach { free($0) }
        }

        // Held across the spawn so a Stop pressed in the same instant either sees the pid or
        // is seen here. A Stop that came first means Mole is never launched at all: sending it
        // SIGINT a moment after it starts would still let it delete whatever it reached first.
        lock.lock()
        if stopRequested {
            lock.unlock()
            close(outPipe[0]); close(outPipe[1])
            close(errPipe[0]); close(errPipe[1])
            return Output(stdout: "", stderr: "", termination: .notStarted, wasStopped: true)
        }
        var pid: pid_t = 0
        let status = posix_spawn(&pid, executable, &actions, &attributes, argv, envp)
        if status == 0 { childPID = pid }
        lock.unlock()

        close(outPipe[1])
        close(errPipe[1])
        guard status == 0 else {
            close(outPipe[0]); close(errPipe[0])
            throw LaunchError.spawn(status)
        }

        // Both pipes drain at once. Reading one to the end before the other deadlocks as soon
        // as Mole fills the unread one's buffer.
        let errorData = LockedData()
        let errorDescriptor = errPipe[0]
        let group = DispatchGroup()
        group.enter()
        DispatchQueue.global(qos: .utility).async {
            errorData.append(Self.readAll(errorDescriptor, onLine: nil))
            close(errorDescriptor)
            group.leave()
        }
        let outputData = Self.readAll(outPipe[0], onLine: onOutput)
        close(outPipe[0])
        group.wait()

        let termination = waitForExit(pid)

        lock.lock()
        let stopped = stopRequested
        lock.unlock()

        return Output(
            stdout: String(decoding: outputData, as: UTF8.self),
            stderr: String(decoding: errorData.value, as: UTF8.self),
            termination: termination,
            wasStopped: stopped)
    }

    /// Waits without reaping, marks the process gone under the lock, and only then reaps it.
    /// Between those two steps the pid still belongs to a zombie, so a Stop racing the exit
    /// signals nothing that could have been reused.
    private func waitForExit(_ pid: pid_t) -> Termination {
        var info = siginfo_t()
        while waitid(P_PID, id_t(pid), &info, WEXITED | WNOWAIT) != 0, errno == EINTR {}

        lock.lock()
        hasExited = true
        lock.unlock()

        var status: Int32 = 0
        while waitpid(pid, &status, 0) < 0, errno == EINTR {}
        let low = status & 0x7f
        if low == 0 { return .exited((status >> 8) & 0xff) }
        return .signaled(low)
    }

    private static func readAll(_ descriptor: Int32, onLine: (@Sendable (String) -> Void)?) -> Data {
        var collected = Data()
        var pending = Data()
        var buffer = [UInt8](repeating: 0, count: 16 * 1024)
        while true {
            let count = buffer.withUnsafeMutableBytes { read(descriptor, $0.baseAddress, $0.count) }
            if count < 0, errno == EINTR { continue }
            guard count > 0 else { break }
            collected.append(contentsOf: buffer[0..<count])
            guard let onLine else { continue }
            pending.append(contentsOf: buffer[0..<count])
            // Whole lines only, so a multi-byte character split across two reads is never
            // decoded in halves.
            while let newline = pending.firstIndex(of: 0x0A) {
                let line = pending[pending.startIndex..<newline]
                onLine(String(decoding: line, as: UTF8.self))
                pending.removeSubrange(pending.startIndex...newline)
            }
        }
        if let onLine, !pending.isEmpty {
            onLine(String(decoding: pending, as: UTF8.self))
        }
        return collected
    }
}

private final class LockedData: @unchecked Sendable {
    private let lock = NSLock()
    private var data = Data()

    func append(_ more: Data) {
        lock.lock()
        data.append(more)
        lock.unlock()
    }

    var value: Data {
        lock.lock()
        defer { lock.unlock() }
        return data
    }
}

import Foundation

// Work that needs an administrator, done through macOS's own authorization prompt.
//
// Disker never shows a password field of its own and never sees the password: the script
// runs through `do shell script … with administrator privileges`, where macOS asks and runs
// it. Mole can't be used for this part. It refuses to run as root ("Run Mole without sudo"),
// and without a terminal it skips its administrator steps rather than asking. So the few
// steps that need one are written out here, each as a fixed command, and the script reports
// every step's result on its own line.

/// One administrator step and the shell commands that perform it.
public struct AdminStep: Sendable, Hashable, Identifiable {
    public let id: String
    /// What the user reads, e.g. "Refresh the DNS cache".
    public let title: String
    /// POSIX shell, run as root. Exit status 0 is success.
    let command: String

    /// The title for use mid-sentence: "refresh the DNS cache", acronyms kept.
    public var phrase: String {
        guard let first = title.first else { return title }
        return first.lowercased() + title.dropFirst()
    }

    public init(id: String, title: String, command: String) {
        self.id = id
        self.title = title
        self.command = command
    }
}

public enum AdminScript {

    /// The marker each step prints, so the result of one is never inferred from another.
    static let okMarker = "DISKER_STEP_OK"
    static let failMarker = "DISKER_STEP_FAIL"

    /// A script that runs each step in its own subshell and reports it.
    ///
    /// `permit` is an `AdminPermit`'s path. Each step looks for it first, so once Stop has
    /// deleted it nothing more starts, even if the password is entered afterwards. The script
    /// keeps it open for reading until it ends, which is how Disker knows it has. Read-only on
    /// purpose: root must never write to a path the user could swap. Steps don't inherit it.
    ///
    /// `owner` is Disker's process. After a crash or force quit the prompt can outlive it with
    /// the permit still there, and opening the pipe with nobody at the other end would leave a
    /// root shell waiting for ever. So the script, and each step, first checks Disker is alive.
    static func script(for steps: [AdminStep], permit: String, owner: pid_t = getpid()) -> String {
        let permit = MoleConfiguration.shellQuoted(permit)
        let check = "[ -e \(permit) ] && kill -0 \(owner) 2>/dev/null || exit 0"
        var lines = [
            "PATH=/usr/bin:/bin:/usr/sbin:/sbin", "export PATH",
            check, "exec 9<\(permit) || exit 0",
        ]
        for (index, step) in steps.enumerated() {
            lines.append(check)
            lines.append("if ( \(step.command) ) </dev/null >/dev/null 2>&1 9<&-; then echo \(okMarker) \(index); else echo \(failMarker) \(index); fi")
        }
        return lines.joined(separator: "\n") + "\n"
    }

    /// Which steps succeeded, by index. A step with no line at all did not run.
    public static func results(in output: String, count: Int) -> [Bool?] {
        var results = [Bool?](repeating: nil, count: count)
        for line in output.split(whereSeparator: \.isNewline) {
            let parts = line.split(separator: " ")
            guard parts.count == 2, let index = Int(parts[1]), results.indices.contains(index) else {
                continue
            }
            if parts[0] == okMarker { results[index] = true }
            if parts[0] == failMarker { results[index] = false }
        }
        return results
    }

    // MARK: - Moving to the Trash as an administrator

    /// Steps that move each path into the user's Trash, for files the user can't move.
    ///
    /// A launchd job is unloaded first, as Mole does, so it isn't left running from the
    /// Trash. Each move re-checks that no folder on the way is a link (a link swapped in
    /// after the preview would point the move somewhere else) and never overwrites anything
    /// already in the Trash. Ownership is left as it is: changing it would follow hard links
    /// out of the moved folder.
    public static func trashSteps(
        for targets: [RemovalTarget], trash: String, userID: uid_t
    ) -> [AdminStep] {
        targets.map { target in
            let path = MoleConfiguration.shellQuoted(target.path)
            let parent = MoleConfiguration.shellQuoted((target.path as NSString).deletingLastPathComponent)
            let name = MoleConfiguration.shellQuoted((target.path as NSString).lastPathComponent)
            var commands: [String] = []
            commands.append("[ -e \(path) ] || [ -L \(path) ] || exit 1")
            commands.append("[ \"$(cd -P \(parent) 2>/dev/null && pwd -P)\" = \(parent) ] || exit 1")
            if target.path.hasPrefix("/Library/LaunchDaemons/"), target.path.hasSuffix(".plist") {
                commands.append("launchctl bootout system \(path) 2>/dev/null; true")
            } else if target.path.hasPrefix("/Library/LaunchAgents/"), target.path.hasSuffix(".plist") {
                commands.append("launchctl bootout gui/\(userID) \(path) 2>/dev/null; true")
            }
            commands.append("dest=\(MoleConfiguration.shellQuoted(trash))/\(name)")
            commands.append("n=1")
            commands.append("while [ -e \"$dest\" ] || [ -L \"$dest\" ]; do dest=\(MoleConfiguration.shellQuoted(trash))/\(name)\" $n\"; n=$((n+1)); done")
            commands.append("mv -n \(path) \"$dest\"")
            commands.append("[ ! -e \(path) ] && [ ! -L \(path) ]")
            return AdminStep(
                id: "trash|" + target.path, title: (target.path as NSString).lastPathComponent,
                command: commands.joined(separator: " && "))
        }
    }

    // MARK: - Running it

    public enum RunResult: Sendable, Equatable {
        /// Each step's result, in order. Nil for a step that didn't report.
        case finished([Bool?])
        /// The user pressed Cancel in the password prompt.
        case cancelled
        /// Stop was pressed first. Steps not yet started won't run, but one already under way
        /// as root may have finished, and its report is lost. The script has ended by now.
        case stopped
        case failed(String)
    }

    /// Runs `steps` as root after macOS asks for an administrator's password.
    ///
    /// The script and the prompt go to `osascript` as arguments, never spliced into
    /// AppleScript source, so no path or name can change what runs. Cancelling the calling
    /// task closes the prompt and keeps any step that hasn't started from running.
    public static func run(_ steps: [AdminStep], prompt: String) async -> RunResult {
        guard !steps.isEmpty else { return .finished([]) }
        guard let permit = AdminPermit() else {
            return .failed("Disker couldn't prepare the administrator step.")
        }
        defer { permit.withdraw() }
        let script = script(for: steps, permit: permit.path)
        let process = MoleProcess(
            executable: "/usr/bin/osascript",
            arguments: [
                "-e", "on run argv",
                "-e", "do shell script (item 1 of argv) with prompt (item 2 of argv) with administrator privileges",
                "-e", "end run",
                script, prompt,
            ],
            environment: ["PATH": "/usr/bin:/bin:/usr/sbin:/sbin", "HOME": NSHomeDirectory()],
            workingDirectory: "/")
        let output: MoleProcess.Output
        // A task of its own, so cancelling this one reaches the process only through the
        // handler below: the permit has to be gone before the prompt is told to close.
        let job = Task { try await process.run() }
        do {
            output = try await withTaskCancellationHandler {
                try await job.value
            } onCancel: {
                permit.withdraw()
                process.stop()
            }
        } catch {
            return .failed(error.localizedDescription)
        }
        if output.termination == .exited(0) {
            return .finished(results(in: output.stdout, count: steps.count))
        }
        if output.wasStopped {
            // The script runs as root and outlives osascript, so a move in hand may still land.
            await permit.waitForScript()
            return .stopped
        }
        // -128 is AppleScript's "User canceled."
        if output.stderr.contains("-128") || output.stderr.lowercased().contains("user canceled") {
            return .cancelled
        }
        let message = output.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
        return .failed(message.isEmpty ? "The administrator step didn't finish." : message)
    }
}

/// Leave for an administrator script to run, which Disker can take back.
///
/// Disker can't signal a process running as root, and that process can outlive the
/// `osascript` that started it. So the permit is a named pipe: deleting it stops further
/// steps, and Disker's end reports whether the script still holds the other one.
final class AdminPermit: Sendable {
    let path: String
    private let writer: Int32

    init?() {
        path = FileManager.default.temporaryDirectory
            .appendingPathComponent("disker-admin-\(UUID().uuidString)").path
        guard mkfifo(path, 0o600) == 0 else { return nil }
        // A pipe can't be opened for writing alone until something reads it, so a reader is
        // opened for a moment.
        let reader = open(path, O_RDONLY | O_NONBLOCK | O_CLOEXEC)
        writer = open(path, O_WRONLY | O_NONBLOCK | O_CLOEXEC)
        if reader >= 0 { close(reader) }
        // No SIGPIPE: writing with no reader is the question being asked, not a mistake.
        guard writer >= 0, fcntl(writer, F_SETNOSIGPIPE, 1) == 0 else {
            if writer >= 0 { close(writer) }
            unlink(path)
            return nil
        }
    }

    deinit {
        close(writer)
        unlink(path)
    }

    func withdraw() { unlink(path) }

    /// Whether a script has the permit open. A full pipe (EAGAIN) still has a reader.
    var isHeld: Bool {
        var byte: UInt8 = 0
        return write(writer, &byte, 1) == 1 || errno != EPIPE
    }

    /// Returns once no script holds the permit. No time limit: a step can take minutes, and
    /// calling the run finished while root is still changing the disk would be untrue.
    func waitForScript() async {
        while isHeld {
            // In a task of its own: the caller is cancelled by now, and its sleeps return at once.
            await Task.detached { try? await Task.sleep(for: .milliseconds(50)) }.value
        }
    }
}

// MARK: - Optimize

/// Optimize's administrator steps, read from Mole's own dry run.
///
/// Each one is a task Mole's preview said it would apply, matched by the task's heading and
/// the exact line Mole prints for it, and performed with the same command Mole runs
/// (`lib/optimize/tasks.sh`, Mole 1.72). Mole decides whether a step is worth doing — a
/// Spotlight rebuild only when search is slow, periodic maintenance only when stale — and
/// says so in the preview. Wording Disker doesn't recognise produces no step at all.
public enum OptimizeAdminSteps {

    struct Rule: Sendable {
        let task: String
        let line: String
        let id: String
        let title: String
        let command: @Sendable (uid_t) -> String
    }

    static let rules: [Rule] = [
        Rule(
            task: "Network Cache Refresh", line: "DNS cache refreshed", id: "dns",
            title: "Refresh the DNS cache",
            command: { _ in
                // Mole reads the service's label from its SIP-protected plist, signals it,
                // and on macOS 27 (which refuses that signal) falls back to the service's
                // own account.
                "dscacheutil -flushcache && label=$(plutil -extract Label raw -o - "
                    + "/System/Library/LaunchDaemons/com.apple.mDNSResponder.plist) && "
                    + "case \"$label\" in com.apple.mDNSResponder|com.apple.mDNSResponder.reloaded) ;; *) exit 1 ;; esac && "
                    + "{ launchctl kill SIGHUP \"system/$label\" || "
                    + "sudo -u _mdnsresponder /usr/bin/killall -u _mdnsresponder -HUP mDNSResponder || true; }"
            }),
        Rule(
            task: "Network Stack Refresh", line: "Network routing table refreshed", id: "route",
            title: "Refresh the routing table", command: { _ in "route -n flush" }),
        Rule(
            task: "Network Stack Refresh", line: "ARP cache cleared", id: "arp",
            title: "Clear the ARP cache", command: { _ in "arp -a -d" }),
        Rule(
            task: "Permission Repair", line: "User directory permissions repaired", id: "permissions",
            title: "Repair home folder permissions",
            command: { uid in "diskutil resetUserPermissions / \(uid)" }),
        Rule(
            task: "Spotlight Optimization", line: "Spotlight index rebuild started", id: "spotlight",
            title: "Rebuild the Spotlight index", command: { _ in "mdutil -E /" }),
        Rule(
            task: "Periodic Maintenance", line: "Periodic maintenance triggered", id: "periodic",
            title: "Run macOS maintenance scripts", command: { _ in "periodic daily weekly monthly" }),
    ]

    /// The administrator steps a preview announced, in Mole's order.
    public static func steps(in categories: [MoleCategory], userID: uid_t = getuid()) -> [AdminStep] {
        var steps: [AdminStep] = []
        for category in categories {
            for item in category.items where item.kind == .cleanable {
                guard let rule = rules.first(where: { $0.task == category.name && $0.line == item.name }),
                    !steps.contains(where: { $0.id == rule.id })
                else { continue }
                steps.append(AdminStep(id: rule.id, title: rule.title, command: rule.command(userID)))
            }
        }
        return steps
    }

    /// The Mole tasks these steps belong to, so the Review can mark them.
    public static func tasks(for steps: [AdminStep]) -> Set<String> {
        Set(steps.compactMap { step in rules.first { $0.id == step.id }?.task })
    }
}

// MARK: - Homebrew

/// Homebrew's record of a cask whose app Disker moved to the Trash.
///
/// Mole uninstalls Homebrew apps through `brew uninstall --cask` so Homebrew stops listing
/// them; otherwise `brew upgrade` would put the app back. Disker does the same after the app
/// is in the Trash, without `--zap`, which would delete more than the plan showed.
public enum HomebrewCask {

    public static func isValidToken(_ token: String) -> Bool {
        guard let first = token.unicodeScalars.first, CharacterSet.alphanumerics.contains(first) else {
            return false
        }
        let allowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyz0123456789-_.@+")
        return token.unicodeScalars.allSatisfy(allowed.contains)
    }

    public static func uninstallArguments(token: String) -> [String]? {
        isValidToken(token) ? ["uninstall", "--cask", token] : nil
    }

    public static func locateBrew() -> String? {
        ["/opt/homebrew/bin/brew", "/usr/local/bin/brew"].first {
            FileManager.default.isExecutableFile(atPath: $0)
        }
    }

    /// Runs `brew uninstall --cask` for one token. Returns nil on success, or why it failed.
    /// Never prompts: with no terminal, a step inside the cask that needs `sudo` fails
    /// rather than asking, and the failure is reported. Cancelling the calling task
    /// interrupts Homebrew as Control-C would.
    public static func forget(token: String) async -> String? {
        guard let arguments = uninstallArguments(token: token) else {
            return "Homebrew's name for it isn't one Disker can pass on."
        }
        guard let brew = locateBrew() else { return "Homebrew wasn't found." }
        var environment = ProcessInfo.processInfo.environment
        environment["PATH"] = "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin"
        environment["HOMEBREW_NO_AUTO_UPDATE"] = "1"
        environment["HOMEBREW_NO_INSTALL_CLEANUP"] = "1"
        environment["HOMEBREW_NO_ENV_HINTS"] = "1"
        environment["NONINTERACTIVE"] = "1"
        environment.removeValue(forKey: "SUDO_ASKPASS")
        let process = MoleProcess(
            executable: brew, arguments: arguments, environment: environment,
            workingDirectory: NSHomeDirectory())
        do {
            let output = try await process.run()
            if output.termination == .exited(0) { return nil }
            if output.wasStopped { return "Stopped before Homebrew finished." }
            let text = ANSIStripper.plainText(output.stderr.isEmpty ? output.stdout : output.stderr)
            return MoleClient.tail(of: text, lines: 2).isEmpty
                ? "Homebrew couldn't finish." : MoleClient.tail(of: text, lines: 2)
        } catch {
            return error.localizedDescription
        }
    }
}

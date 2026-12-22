import Darwin
import Foundation

// Removal that Disker does itself, for the tools whose Mole command cannot finish without a
// terminal: Installers (Mole only offers an interactive selector) and Uninstall (Mole refuses
// to confirm a removal nobody typed "y" for). Both move files to the Trash, so a mistake can
// be put back, and both act only on paths their preview listed.

/// A file or folder as one `lstat` saw it. A path whose identity changed between the preview
/// and the run was replaced in the meantime, and is not what the user reviewed.
public struct FileIdentity: Sendable, Hashable {
    public let device: UInt64
    public let inode: UInt64
    public let type: UInt16
    /// Regular files only. A folder's own size says nothing about its contents.
    public let size: UInt64?

    public init(device: UInt64, inode: UInt64, type: UInt16, size: UInt64?) {
        self.device = device
        self.inode = inode
        self.type = type
        self.size = size
    }

    /// Never follows a symlink: a link is identified as the link.
    public static func capture(_ path: String) -> FileIdentity? {
        var info = stat()
        guard lstat(path, &info) == 0 else { return nil }
        let type = UInt16(info.st_mode) & UInt16(S_IFMT)
        return FileIdentity(
            device: UInt64(bitPattern: Int64(info.st_dev)), inode: UInt64(info.st_ino), type: type,
            size: type == UInt16(S_IFREG) ? UInt64(info.st_size) : nil)
    }

    public static func capture(_ paths: [String]) -> [String: FileIdentity] {
        var result: [String: FileIdentity] = [:]
        for path in paths {
            if let identity = capture(path) { result[path] = identity }
        }
        return result
    }
}

/// One thing a run will move to the Trash.
public struct RemovalTarget: Sendable, Hashable, Identifiable {
    public var id: String { path }
    public let path: String
    public let size: UInt64?
    /// Uninstall: the app it belongs to.
    public let group: String?
    /// Outside the home folder and owned by the system, so only an administrator can move it.
    public let needsAdmin: Bool

    public init(path: String, size: UInt64?, group: String? = nil, needsAdmin: Bool = false) {
        self.path = path
        self.size = size
        self.group = group
        self.needsAdmin = needsAdmin
    }
}

// MARK: - What may be removed at all

/// The last word on a path, whatever a preview says: locations Disker never moves.
///
/// Mole's own plans never list these, so this is a backstop against a misread line, a
/// changed output format, or a plan that names a folder everything else lives in.
public enum RemovalGuard {

    /// Folders that hold other things. Removing one would take far more than the item asked
    /// for, so they are refused even though a path inside them is fine.
    static func containers(home: String) -> Set<String> {
        let system = [
            "/", "/Applications", "/Applications/Utilities", "/Library", "/System", "/Users",
            "/Users/Shared", "/Volumes", "/bin", "/sbin", "/usr", "/usr/local", "/usr/local/bin",
            "/opt", "/opt/homebrew", "/private", "/private/etc", "/private/var", "/private/tmp",
            "/etc", "/var", "/tmp", "/cores", "/dev",
        ]
        let libraryFolders = [
            "Application Support", "Application Scripts", "Caches", "Containers",
            "Group Containers", "LaunchAgents", "LaunchDaemons", "Logs", "Preferences",
            "PrivilegedHelperTools", "Saved Application State", "WebKit", "Cookies",
            "HTTPStorages", "Extensions", "Internet Plug-Ins", "PreferencePanes", "Services",
            "Frameworks", "Fonts", "Receipts", "Audio", "Mail", "Messages", "Safari",
            "Mobile Documents", "CloudStorage", "Keychains", "Developer", "Downloads",
        ]
        let homeFolders = [
            "", "/Library", "/Desktop", "/Documents", "/Downloads", "/Movies", "/Music",
            "/Pictures", "/Public", "/Applications", "/.Trash", "/.config", "/.local",
        ]
        var result = Set(system)
        result.formUnion(homeFolders.map { home + $0 })
        for library in ["/Library", home + "/Library"] {
            result.formUnion(libraryFolders.map { library + "/" + $0 })
        }
        return result
    }

    /// Why `path` must not be moved, or nil when it may.
    public static func refusal(for path: String, home: String = NSHomeDirectory()) -> String? {
        guard path.hasPrefix("/") else { return "It isn't a full path." }
        let components = path.split(separator: "/", omittingEmptySubsequences: false).dropFirst()
        if path != "/" {
            if components.contains(where: { $0.isEmpty || $0 == "." || $0 == ".." }) {
                return "Its path isn't in plain form."
            }
        }
        if path.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) {
            return "Its path contains control characters."
        }
        if containers(home: home).contains(path) { return "It's a folder other things live in." }
        if home.hasPrefix(path + "/") { return "It contains your home folder." }
        let trash = home + "/.Trash"
        if path.hasPrefix(trash + "/") { return "It's already in the Trash." }
        for system in ["/System/", "/bin/", "/sbin/", "/usr/bin/", "/usr/sbin/", "/usr/lib/",
            "/usr/libexec/", "/usr/share/", "/private/var/db/", "/private/etc/", "/etc/", "/dev/"]
        where path.hasPrefix(system) {
            // The Data volume's own mount point is how some tools spell ordinary paths.
            if system == "/System/", path.hasPrefix("/System/Volumes/Data/") { continue }
            return "It's part of macOS."
        }
        return nil
    }

    /// Whether `path` is the running app, or inside it, or contains it.
    public static func isOwnBundle(_ path: String, ownBundlePath: String) -> Bool {
        let own = canonical(ownBundlePath)
        let candidate = canonical(path)
        return candidate == own || own.hasPrefix(candidate + "/") || candidate.hasPrefix(own + "/")
    }

    /// For an administrator move: the path must not sit below a folder the user could swap
    /// for a link while the move waits for the password. Only the item's own folder may be
    /// writable (that is usually why the move needs a password in the first place: the item
    /// is not), never one above it.
    public static func adminRefusal(
        for path: String, isWritable: (String) -> Bool = { access($0, W_OK) == 0 }
    ) -> String? {
        var ancestor = (path as NSString).deletingLastPathComponent
        ancestor = (ancestor as NSString).deletingLastPathComponent
        while ancestor != "/" && !ancestor.isEmpty {
            if isWritable(ancestor) {
                return "A folder above it can be changed without a password."
            }
            ancestor = (ancestor as NSString).deletingLastPathComponent
        }
        return nil
    }

    /// A path with links resolved and no trailing slash, for comparing two spellings.
    public static func canonicalPath(_ path: String) -> String { canonical(path) }

    static func canonical(_ path: String) -> String {
        var value = URL(fileURLWithPath: path).resolvingSymlinksInPath().path
        while value.count > 1, value.hasSuffix("/") { value.removeLast() }
        return value
    }
}

// MARK: - From a preview to the exact paths

/// Turns a reviewed preview into the exact list a run moves, refusing anything the preview
/// did not list.
public enum RemovalPlanner {

    public enum Refusal: Error, Sendable, Equatable {
        case nothingChosen
        case notInPreview(String)
        case unsafe(path: String, reason: String)
        case appsNotCovered
        case ownApp

        public var explanation: String {
            switch self {
            case .nothingChosen: return "Nothing is selected."
            case .notInPreview(let path):
                return "\(path) wasn't in the preview, so Disker won't remove it."
            case .unsafe(let path, let reason): return "Disker won't remove \(path). \(reason)"
            case .appsNotCovered:
                return "Mole's plan doesn't list the apps you chose, so Disker won't remove anything."
            case .ownApp: return "Disker can't uninstall itself."
            }
        }
    }

    /// File types Mole treats as installers.
    public static let installerExtensions: Set<String> = ["dmg", "pkg", "mpkg", "iso", "xip", "zip"]

    /// The installers to move: exactly the chosen ones, each of which the preview listed.
    public static func installerTargets(
        preview: MolePreview, selected: Set<String>, home: String = NSHomeDirectory()
    ) throws(Refusal) -> [RemovalTarget] {
        guard preview.operation == .installer, !selected.isEmpty else { throw .nothingChosen }
        let listed = Dictionary(preview.paths.map { ($0.path, $0) }, uniquingKeysWith: { first, _ in first })
        var targets: [RemovalTarget] = []
        for path in selected.sorted() {
            guard let entry = listed[path] else { throw .notInPreview(path) }
            if let reason = RemovalGuard.refusal(for: path, home: home) {
                throw .unsafe(path: path, reason: reason)
            }
            guard installerExtensions.contains((path as NSString).pathExtension.lowercased()) else {
                throw .unsafe(path: path, reason: "It isn't an installer.")
            }
            targets.append(RemovalTarget(path: path, size: entry.size))
        }
        return targets
    }

    /// The installers ticked when the Review first opens: disk images, packages and Xcode
    /// archives, which exist only to install something. Zip archives start unticked, since
    /// one that holds an app may also be the only copy of something the user kept.
    public static func defaultInstallerSelection(_ preview: MolePreview) -> Set<String> {
        Set(preview.paths.map(\.path).filter {
            let type = ($0 as NSString).pathExtension.lowercased()
            return installerExtensions.contains(type) && type != "zip"
        })
    }

    /// The rows of Mole's uninstall plan that go: each selected app's bundle and the
    /// leftovers listed with it, never personal data Mole keeps or rows it only shows.
    /// A row inside another row is dropped, since moving the outer one takes it along.
    public static func uninstallTargets(
        preview: MolePreview, appPaths: [String], ownBundlePath: String,
        home: String = NSHomeDirectory()
    ) throws(Refusal) -> [RemovalTarget] {
        guard preview.operation == .uninstall, !appPaths.isEmpty else { throw .nothingChosen }
        guard preview.coversApps(appPaths) else { throw .appsNotCovered }
        var seen: Set<String> = []
        var rows: [MolePathEntry] = []
        for entry in preview.paths where MolePreview.isUninstallRemoval(entry) {
            if seen.insert(entry.path).inserted { rows.append(entry) }
        }
        var targets: [RemovalTarget] = []
        for entry in rows {
            if RemovalGuard.isOwnBundle(entry.path, ownBundlePath: ownBundlePath) { throw .ownApp }
            if let reason = RemovalGuard.refusal(for: entry.path, home: home) {
                throw .unsafe(path: entry.path, reason: reason)
            }
            let nested = rows.contains { $0.path != entry.path && entry.path.hasPrefix($0.path + "/") }
            if nested { continue }
            targets.append(
                RemovalTarget(
                    path: entry.path, size: entry.size, group: entry.group,
                    needsAdmin: entry.section == MolePreview.UninstallSection.system))
        }
        guard !targets.isEmpty else { throw .appsNotCovered }
        return targets
    }
}

// MARK: - Moving to the Trash

/// What a removal run did, item by item.
public struct RemovalOutcome: Sendable {
    public struct Failure: Sendable, Hashable, Identifiable {
        public var id: String { target.path }
        public let target: RemovalTarget
        public let reason: String

        public init(target: RemovalTarget, reason: String) {
            self.target = target
            self.reason = reason
        }
    }

    public var moved: [RemovalTarget] = []
    public var failed: [Failure] = []
    /// Couldn't be moved without an administrator; the caller asks for one.
    public var needsAdmin: [RemovalTarget] = []
    /// Not reached because the run was stopped.
    public var notReached: [RemovalTarget] = []

    public init() {}

    public var movedBytes: UInt64 { moved.reduce(0) { $0 &+ ($1.size ?? 0) } }
}

/// Moves targets to the Trash one at a time, checking each is still what the preview saw.
public struct RemovalExecutor: Sendable {
    public typealias Mover = @Sendable (URL) throws -> Void

    let mover: Mover

    public init(mover: @escaping Mover) {
        self.mover = mover
    }

    /// The real thing: Finder's Trash, so every item can be put back.
    public static let trash = RemovalExecutor { url in
        try FileManager.default.trashItem(at: url, resultingItemURL: nil)
    }

    /// `onProgress` is told about each item as it is finished, with whether it moved.
    public func run(
        _ targets: [RemovalTarget], identities: [String: FileIdentity],
        isCancelled: @Sendable () -> Bool = { Task.isCancelled },
        onProgress: @Sendable (RemovalTarget, Bool) -> Void = { _, _ in }
    ) -> RemovalOutcome {
        var outcome = RemovalOutcome()
        for (index, target) in targets.enumerated() {
            if isCancelled() {
                outcome.notReached = Array(targets[index...].filter { !$0.needsAdmin })
                outcome.needsAdmin += targets[index...].filter(\.needsAdmin)
                return outcome
            }
            if target.needsAdmin {
                outcome.needsAdmin.append(target)
                continue
            }
            guard let current = FileIdentity.capture(target.path) else {
                outcome.failed.append(.init(target: target, reason: "It's no longer there."))
                onProgress(target, false)
                continue
            }
            // A path the preview couldn't identify is not one it reviewed.
            guard let before = identities[target.path], before == current else {
                outcome.failed.append(.init(target: target, reason: "It changed after the preview."))
                onProgress(target, false)
                continue
            }
            do {
                try mover(URL(fileURLWithPath: target.path))
                outcome.moved.append(target)
                onProgress(target, true)
            } catch {
                if Self.isPermissionProblem(error) {
                    outcome.needsAdmin.append(target)
                } else {
                    outcome.failed.append(.init(target: target, reason: error.localizedDescription))
                    onProgress(target, false)
                }
            }
        }
        return outcome
    }

    static func isPermissionProblem(_ error: Error) -> Bool {
        let error = error as NSError
        if error.domain == NSCocoaErrorDomain,
            error.code == CocoaError.fileWriteNoPermission.rawValue
                || error.code == CocoaError.fileReadNoPermission.rawValue
        {
            return true
        }
        let underlying = (error.userInfo[NSUnderlyingErrorKey] as? NSError) ?? error
        return underlying.domain == NSPOSIXErrorDomain
            && (underlying.code == Int(EACCES) || underlying.code == Int(EPERM))
    }
}

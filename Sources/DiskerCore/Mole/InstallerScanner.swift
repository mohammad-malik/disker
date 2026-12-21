import Foundation

/// Finds installer files the way `mole installer` does, so Disker can list them with full
/// paths and move the chosen ones to the Trash.
///
/// Mole 1.72's installer command has no non-interactive form: it only draws a selector and
/// deletes what is picked there, permanently. Its rules are simple and are copied here from
/// `bin/installer.sh`: the same folders, two levels deep, files only (never a link), the same
/// file types, and a zip counts only when one of its first 50 entries is an app, package,
/// disk image or Xcode archive.
public struct InstallerScanner: Sendable {

    public struct Location: Sendable, Hashable {
        public let label: String
        public let url: URL

        public init(label: String, url: URL) {
            self.label = label
            self.url = url
        }
    }

    /// Mole's `INSTALLER_SCAN_PATHS`, in its order, with the names Mole shows beside each row.
    public static func defaultLocations(home: String = NSHomeDirectory()) -> [Location] {
        let entries: [(String, String)] = [
            ("Downloads", home + "/Downloads"),
            ("Desktop", home + "/Desktop"),
            ("Documents", home + "/Documents"),
            ("Public", home + "/Public"),
            ("Downloads", home + "/Library/Downloads"),
            ("Shared", "/Users/Shared"),
            ("Shared", "/Users/Shared/Downloads"),
            ("Homebrew", home + "/Library/Caches/Homebrew"),
            ("iCloud Drive", home + "/Library/Mobile Documents/com~apple~CloudDocs/Downloads"),
            ("Mail", home + "/Library/Containers/com.apple.mail/Data/Library/Mail Downloads"),
            ("Telegram", home + "/Library/Application Support/Telegram Desktop"),
            ("Telegram", home + "/Downloads/Telegram Desktop"),
        ]
        return entries.map { Location(label: $0.0, url: URL(fileURLWithPath: $0.1)) }
    }

    /// Mole's `INSTALLER_SCAN_MAX_DEPTH_DEFAULT`: the folder's own files and one level below.
    public static let maxDepth = 2
    /// Mole's `MAX_ZIP_ENTRIES`.
    public static let zipEntriesInspected = 50

    public typealias ZipLister = @Sendable (URL) -> [String]?

    let locations: [Location]
    let listZip: ZipLister

    public init(locations: [Location] = defaultLocations(), listZip: @escaping ZipLister = InstallerScanner.zipinfo) {
        self.locations = locations
        self.listZip = listZip
    }

    /// Every installer found, largest first, each with its identity for the run to check.
    public func scan() -> (entries: [MolePathEntry], identities: [String: FileIdentity]) {
        var seen: Set<String> = []
        var found: [MolePathEntry] = []
        let manager = FileManager.default
        let keys: [URLResourceKey] = [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey, .isDirectoryKey]
        for location in locations {
            var isDirectory: ObjCBool = false
            guard manager.fileExists(atPath: location.url.path, isDirectory: &isDirectory),
                isDirectory.boolValue
            else { continue }
            let rootDepth = location.url.standardizedFileURL.pathComponents.count
            guard let enumerator = manager.enumerator(
                at: location.url, includingPropertiesForKeys: keys,
                options: [.skipsPackageDescendants], errorHandler: { _, _ in true })
            else { continue }
            while let url = enumerator.nextObject() as? URL {
                let depth = url.standardizedFileURL.pathComponents.count - rootDepth
                let values = try? url.resourceValues(forKeys: Set(keys))
                if values?.isDirectory == true, values?.isSymbolicLink != true {
                    if depth >= Self.maxDepth { enumerator.skipDescendants() }
                    continue
                }
                guard depth <= Self.maxDepth, values?.isSymbolicLink != true,
                    values?.isRegularFile == true
                else { continue }
                let type = url.pathExtension.lowercased()
                guard RemovalPlanner.installerExtensions.contains(type) else { continue }
                if type == "zip", !isInstallerZip(url) { continue }
                // Under the location as it was given, so `/private/var` isn't renamed `/var`.
                let path = location.url.path + "/" + url.pathComponents.suffix(depth).joined(separator: "/")
                guard seen.insert(path).inserted else { continue }
                found.append(
                    MolePathEntry(
                        section: location.label, path: path,
                        size: values?.fileSize.map { UInt64($0) }))
            }
        }
        found.sort { ($0.size ?? 0) > ($1.size ?? 0) }
        return (found, FileIdentity.capture(found.map(\.path)))
    }

    /// Mole's rule: one of the first 50 entries is an `.app`, `.pkg`, `.dmg` or `.xip`.
    /// A zip that cannot be listed is an ordinary file, not an installer.
    func isInstallerZip(_ url: URL) -> Bool {
        guard let entries = listZip(url) else { return false }
        return Self.zipLooksLikeInstaller(entries)
    }

    public static func zipLooksLikeInstaller(_ entries: [String]) -> Bool {
        entries.prefix(zipEntriesInspected).contains { entry in
            let lowered = entry.lowercased()
            return [".app", ".pkg", ".dmg", ".xip"].contains { suffix in
                lowered.hasSuffix(suffix) || lowered.contains(suffix + "/")
            }
        }
    }

    /// Lists a zip's entries with `zipinfo -1`, giving up after ten seconds as Mole does.
    public static let zipinfo: ZipLister = { url in
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/zipinfo")
        process.arguments = ["-1", url.path]
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        process.standardInput = FileHandle.nullDevice
        do { try process.run() } catch { return nil }
        let deadline = DispatchTime.now() + 10
        let reader = DispatchQueue.global(qos: .utility)
        let box = DataBox()
        let done = DispatchSemaphore(value: 0)
        reader.async {
            box.data = pipe.fileHandleForReading.readDataToEndOfFile()
            done.signal()
        }
        if done.wait(timeout: deadline) == .timedOut {
            process.terminate()
            return nil
        }
        process.waitUntilExit()
        guard process.terminationStatus == 0 else { return nil }
        return String(decoding: box.data, as: UTF8.self).split(separator: "\n").map(String.init)
    }
}

private final class DataBox: @unchecked Sendable {
    var data = Data()
}

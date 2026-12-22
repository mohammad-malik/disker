import Foundation

/// The `.command` file that opens Clean in Terminal, the one optional Terminal run left.
///
/// Every tool finishes inside Disker. This exists only for Clean's system caches: Mole cleans
/// those only with an administrator password it asks for itself in a terminal, it refuses
/// to run as root, and Disker never collects a password. So "Clean in Terminal Instead" is
/// offered beside the in-app Clean, never in place of it.
///
/// A `.command` file rather than AppleScript: opening a document in Terminal needs no
/// Automation permission, which an earlier AppleScript handoff did and silently hung on.
///
/// The script checks the preview's authorization again itself, immediately before it starts
/// Mole: the preview's age, and a SHA-256 of the whitelist and project-folder files against
/// the digests taken with the preview. Disker checks the same things before it opens
/// Terminal, but Terminal can take a moment to start, and nothing should run against files
/// that changed in between. Each handoff gets its own file in its own folder, and the script
/// deletes both when it starts.
public enum MoleHandoff {

    /// What the user should know before Mole starts, said in Terminal above the command.
    /// Checked against Mole 1.72's clean.sh: an active admin session is adopted silently;
    /// otherwise it offers the password prompt (Enter continues, Space skips) and then
    /// deletes without asking.
    public static let intro =
        "Mole asks whether to include system caches, which needs your administrator "
        + "password (Space skips them). If an administrator session is already active, it "
        + "includes them without asking. Then it deletes everything it found permanently, "
        + "without asking again."

    public static func script(
        command: String,
        authorization: MoleAuthorization,
        takenAt: Date,
        directory: URL = MoleConfigFile.defaultDirectory,
        validity: TimeInterval = MoleRunGate.previewValidity
    ) -> String {
        let quote = MoleConfiguration.shellQuoted
        let whitelist = MoleConfigFile(kind: .whitelist, directory: directory).url.path
        let purgePaths = MoleConfigFile(kind: .purgePaths, directory: directory).url.path
        let deadline = Int(takenAt.timeIntervalSince1970 + validity)
        return """
            #!/bin/zsh
            # Written by Disker for one handoff. Deletes itself when it starts.
            /bin/rm -f -- "$0" 2>/dev/null
            /bin/rmdir -- "${0:h}" 2>/dev/null
            clear 2>/dev/null
            print -P "%BDisker handed this to Mole.%b"
            print -r -- \(quote(intro))
            print ""

            disker_digest() {
              if [[ -e "$1" || -L "$1" ]]; then
                /usr/bin/shasum -a 256 < "$1" 2>/dev/null | /usr/bin/awk '{print $1}'
              else
                print -r -- missing
              fi
            }
            disker_refuse() {
              print -r -- "$1"
              print "Nothing was run. Preview again in Disker."
              exit 1
            }
            if (( $(/bin/date +%s) > \(deadline) )); then
              disker_refuse "Disker's preview is over 15 minutes old."
            fi
            if [[ "$(disker_digest \(quote(whitelist)))" != \(quote(authorization.whitelist.token)) ]]; then
              disker_refuse "Mole's protected locations changed after Disker's preview."
            fi
            if [[ "$(disker_digest \(quote(purgePaths)))" != \(quote(authorization.purgePaths.token)) ]]; then
              disker_refuse "Mole's project folders changed after Disker's preview."
            fi

            \(command)
            print ""
            print "You can close this window. Re-scan in Disker to see the change."

            """
    }

    /// Writes the script to a new folder of its own, so two handoffs never share a file and
    /// nothing else can have put one there first.
    public static func write(
        _ script: String, in base: URL = FileManager.default.temporaryDirectory
    ) throws -> URL {
        let folder = base.appendingPathComponent("Disker-Handoff-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(
            at: folder, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        let url = folder.appendingPathComponent("Disker Mole Clean.command")
        guard FileManager.default.createFile(
            atPath: url.path, contents: Data(script.utf8), attributes: [.posixPermissions: 0o700])
        else {
            throw CocoaError(.fileWriteUnknown, userInfo: [NSFilePathErrorKey: url.path])
        }
        return url
    }
}

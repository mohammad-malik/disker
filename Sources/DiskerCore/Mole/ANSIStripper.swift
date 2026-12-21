import Foundation

/// Turns terminal output into plain text.
///
/// Mole colours its output even into a pipe, and its spinners redraw a line in place with a
/// carriage return. Both would otherwise end up in parsed names and in the "Show Details" log.
public enum ANSIStripper {
    /// CSI sequences (`ESC [ … final`), OSC sequences (`ESC ] … BEL` or `ESC \`), and the
    /// two-byte escapes such as `ESC ( B` and `ESC =`.
    private static let pattern = try! NSRegularExpression(
        pattern: "\u{1B}\\[[0-?]*[ -/]*[@-~]|\u{1B}\\][^\u{07}\u{1B}]*(?:\u{07}|\u{1B}\\\\)|\u{1B}[()][A-Za-z0-9]|\u{1B}[=>78DEHM]")

    public static func strip(_ input: String) -> String {
        let range = NSRange(input.startIndex..<input.endIndex, in: input)
        return pattern.stringByReplacingMatches(
            in: input, options: [], range: range, withTemplate: "")
    }

    /// Strips escapes and resolves carriage returns, keeping what a terminal would finally
    /// show on each line. Backspaces and other control characters are dropped.
    public static func plainText(_ input: String) -> String {
        strip(input)
            .split(separator: "\n", omittingEmptySubsequences: false)
            .map { line -> String in
                let visible = line.split(separator: "\r", omittingEmptySubsequences: false)
                    .last(where: { !$0.isEmpty }) ?? ""
                return String(visible.unicodeScalars.filter {
                    $0 == "\t" || $0.value >= 0x20 && $0.value != 0x7F
                }.map(Character.init))
            }
            .joined(separator: "\n")
    }
}

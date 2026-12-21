import Foundation

/// An app that does not answer must not freeze SkyDrive: scripts run on the main thread, and an Apple Event waits
/// two minutes by default. Every script gets an Apple Event timeout; the app's silence becomes a plain error.
public enum ScriptTimeout {
    public static let seconds = 12

    /// `source` inside `with timeout`, unless it declares handlers, properties or `use` lines (those must stay
    /// at the top level) or already sets its own timeout.
    public static func guarded(_ source: String, seconds: Int = ScriptTimeout.seconds) -> String {
        let lines = source.split(separator: "\n", omittingEmptySubsequences: false).map { $0.trimmingCharacters(in: .whitespaces).lowercased() }
        let topLevelOnly = lines.contains { l in
            (l.hasPrefix("on ") && !l.hasPrefix("on error")) || l.hasPrefix("to ") || l.hasPrefix("property ") || l.hasPrefix("use ")
                || l.hasPrefix("script ") || l.hasPrefix("global ")
        }
        if topLevelOnly || lines.contains(where: { $0.hasPrefix("with timeout") }) { return source }
        return "with timeout of \(seconds) seconds\n\(source)\nend timeout"
    }
}

import Foundation

/// Regular expressions that are written in the source as literals. A pattern that does not compile is a mistake in the code
/// that the first test touching it finds; in the app it must never stop the process, so it turns into an expression that
/// matches nothing, and the pattern is kept in `failures` for the test that checks the list is empty.
public enum SafeRegex {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var _failures: [String] = []

    /// Patterns that did not compile (empty in a healthy build).
    public static var failures: [String] { lock.withLock { _failures } }

    /// The compiled expression, or nil when the pattern is not valid.
    public static func compile(_ pattern: String, options: NSRegularExpression.Options = []) -> NSRegularExpression? {
        try? NSRegularExpression(pattern: pattern, options: options)
    }

    /// For literals in the source: the expression, or one that matches nothing (and a line in `failures`).
    public static func make(pattern: String, options: NSRegularExpression.Options = []) -> NSRegularExpression {
        if let regex = compile(pattern, options: options) { return regex }
        lock.withLock { _failures.append(pattern) }
        return neverMatching
    }

    /// Matches nothing, whatever the text.
    static let neverMatching: NSRegularExpression = {
        for pattern in ["(?!)", "[^\\s\\S]", "\\b\\B"] {
            if let regex = compile(pattern) { return regex }
        }
        preconditionFailure("not one of the never-matching patterns compiles")      // cannot happen: the first one is plain ICU
    }()
}

import Foundation

/// Which apps a script talks to, read from its text: «tell application "Finder"», «application id "com.apple.Safari"».
public enum ScriptTargets {
    public static func names(in source: String) -> [String] {
        guard let re = try? NSRegularExpression(pattern: #"application\s+(?:id\s+)?"([^"\\]{1,120})""#, options: [.caseInsensitive]) else { return [] }
        let ns = source as NSString
        var out: [String] = []
        for m in re.matches(in: source, range: NSRange(location: 0, length: ns.length)) where m.numberOfRanges > 1 {
            let name = ns.substring(with: m.range(at: 1))
            if !out.contains(name) { out.append(name) }
        }
        return out
    }
}

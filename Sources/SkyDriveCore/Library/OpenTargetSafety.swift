import Foundation

/// What the model may ask the library to open: a web page, a mail address, or a bare address like «apple.com» or «localhost:3000».
/// Anything with another scheme (file:, javascript:, data:, ssh:, an app's own scheme) is not opened on its word.
public enum OpenTargetSafety {
    public static func isAllowed(_ raw: String) -> Bool {
        let t = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty, !t.contains("\n"), t.count <= 2048 else { return false }
        let l = t.lowercased()
        if l.hasPrefix("mailto:") { return true }
        if let r = l.range(of: "://") {
            return ["http", "https"].contains(String(l[l.startIndex..<r.lowerBound]))
        }
        guard let colon = l.firstIndex(of: ":") else { return true }          // «apple.com», «apple.com/page»
        // «host:3000» and «host:3000/path» are an address with a port; «javascript:…» and «file:…» are not
        let head = l[l.startIndex..<colon]
        let rest = l[l.index(after: colon)...]
        let port = rest.prefix { $0.isNumber }
        let after = rest.dropFirst(port.count)
        return !head.contains("/") && !port.isEmpty && (after.isEmpty || after.first == "/")
    }
}

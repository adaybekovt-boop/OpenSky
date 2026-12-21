import Foundation

/// The person's own additions to what SkyDrive never reads: one line each, a bundle id of an app («com.bank.app»)
/// or a word from a window title («Мой банк»). Stored where the shield already looks.
public enum ShieldList {
    static let bundlesKey = "skydrive.shield.bundles"
    static let titlesKey = "skydrive.shield.titles"

    /// A bundle id has dots and no spaces; anything else is a piece of a window title.
    public static func parse(_ text: String) -> (bundles: [String], titles: [String]) {
        var bundles: [String] = []
        var titles: [String] = []
        for raw in text.split(whereSeparator: { $0 == "\n" || $0 == "," }) {
            let line = raw.trimmingCharacters(in: .whitespaces)
            guard !line.isEmpty, line.count <= 120 else { continue }
            if line.contains("."), !line.contains(" "), line.first != ".", line.last != "." {
                if !bundles.contains(line) { bundles.append(line) }
            } else if !titles.contains(line) {
                titles.append(line)
            }
        }
        return (bundles, titles)
    }

    public static func render(bundles: [String], titles: [String]) -> String { (bundles + titles).joined(separator: "\n") }

    public static func stored(in d: UserDefaults = .standard) -> String {
        render(bundles: d.stringArray(forKey: bundlesKey) ?? [], titles: d.stringArray(forKey: titlesKey) ?? [])
    }

    public static func store(_ text: String, in d: UserDefaults = .standard) {
        let parsed = parse(text)
        if parsed.bundles.isEmpty { d.removeObject(forKey: bundlesKey) } else { d.set(parsed.bundles, forKey: bundlesKey) }
        if parsed.titles.isEmpty { d.removeObject(forKey: titlesKey) } else { d.set(parsed.titles, forKey: titlesKey) }
    }
}

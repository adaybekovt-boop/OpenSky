import Foundation

public struct AppEntry: Codable, Sendable, Equatable, Identifiable {
    public var id: String { bundleID }
    public let bundleID: String
    public let englishName: String
    public let localizedName: String
    public let aliases: [String]
    public let appURL: URL
    public let urlSchemes: [String]
    public let hasScriptingDictionary: Bool

    public init(
        bundleID: String,
        englishName: String,
        localizedName: String,
        aliases: [String],
        appURL: URL,
        urlSchemes: [String],
        hasScriptingDictionary: Bool
    ) {
        self.bundleID = bundleID
        self.englishName = englishName
        self.localizedName = localizedName
        self.aliases = aliases
        self.appURL = appURL
        self.urlSchemes = urlSchemes
        self.hasScriptingDictionary = hasScriptingDictionary
    }

    public var displayName: String {
        localizedName.isEmpty ? englishName : localizedName
    }

    public var isChromium: Bool {
        let lower = bundleID.lowercased()
        return lower.contains("brave")
            || lower.contains("google.chrome")
            || lower.contains("microsoft.edgemac")
            || lower.contains("chromium")
            || lower.contains("company.thebrowser.browser") // Arc
            || lower.contains("vivaldi")
            || lower.contains("operasoftware")
    }

    /// A browser whose tabs can be listed and closed by a script (Chromium backend or SafariBackend): Chromium family and Safari.
    public var isTabScriptable: Bool {
        isChromium || bundleID.lowercased().contains("apple.safari")
    }

    /// Any browser that opens a link: Chromium family, Safari, Firefox, DuckDuckGo, Orion.
    public var isWebBrowser: Bool {
        if isChromium { return true }
        let lower = bundleID.lowercased()
        return lower.contains("apple.safari") || lower.contains("org.mozilla.firefox") || lower.contains("duckduckgo") || lower.contains("kagi.orion")
    }

    public var isElectron: Bool {
        let lower = bundleID.lowercased()
        if lower.contains("vscode") || lower.contains("discord") || lower.contains("slack")
            || lower.contains("notion") || lower.contains("obsidian") || lower.contains("claude") {
            return true
        }
        let electronFramework = appURL
            .appendingPathComponent("Contents/Frameworks/Electron Framework.framework")
        return FileManager.default.fileExists(atPath: electronFramework.path)
    }
}

public struct AppMatch: Sendable, Equatable {
    public let app: AppEntry
    public let matchedAlias: String
    public let score: Double

    public init(app: AppEntry, matchedAlias: String, score: Double) {
        self.app = app
        self.matchedAlias = matchedAlias
        self.score = score
    }
}

public struct AppCatalog: Sendable {
    public let entries: [AppEntry]
    private let byBundleID: [String: AppEntry]
    private let aliasIndex: [(normalized: String, appIndex: Int, rawAlias: String)]
    /// The alias names as scalar arrays (the distance runs on these) and a table for exact hits: both built once.
    private let aliasScalars: [[UInt32]]
    private let exactIndex: [String: Int]
    /// Phonetic key → apps with an alias that sounds like it (EntityDictionary.key). Built once.
    private let phoneticIndex: [String: Set<Int>]
    private let dictionary: EntityDictionary
    /// Router asks the same spans again and again (every pattern, every trimming attempt): the answer is kept.
    private let memo = MatchMemo()

    public init(entries: [AppEntry], dictionary: EntityDictionary = .shared) {
        self.entries = entries
        self.dictionary = dictionary
        var map: [String: AppEntry] = [:]
        var aliases: [(String, Int, String)] = []

        for (idx, entry) in entries.enumerated() {
            map[entry.bundleID.lowercased()] = entry
            var seen = Set<String>()
            let allRaw = [entry.englishName, entry.localizedName] + entry.aliases
            for raw in allRaw {
                let norm = FuzzyMatcher.normalize(raw)
                guard !norm.isEmpty, seen.insert(norm).inserted else { continue }
                aliases.append((norm, idx, raw))
            }
        }
        self.byBundleID = map
        self.aliasIndex = aliases
        self.aliasScalars = aliases.map { $0.0.unicodeScalars.map(\.value) }
        var exact: [String: Int] = [:]
        for (i, a) in aliases.enumerated() where exact[a.0] == nil { exact[a.0] = i }
        self.exactIndex = exact
        var phonetic: [String: Set<Int>] = [:]
        for a in aliases {
            let k = EntityDictionary.key(a.2)
            if k.count >= 3 { phonetic[k, default: []].insert(a.1) }
        }
        self.phoneticIndex = phonetic
    }

    public func app(bundleID: String) -> AppEntry? {
        byBundleID[bundleID.lowercased()]
    }

    public func app(forURLScheme scheme: String) -> AppEntry? {
        let target = scheme.lowercased()
        return entries.first { $0.urlSchemes.contains { $0.lowercased() == target } }
    }

    public func bestMatch(for query: String, threshold: Double = 0.72) -> AppMatch? {
        // A correction the user taught wins, and is checked before the memo so it applies at once.
        if EntityDictionary.learnedScore >= threshold, let id = dictionary.learnedBundleID(for: query), let app = app(bundleID: id) {
            return AppMatch(app: app, matchedAlias: query, score: EntityDictionary.learnedScore)
        }
        let key = "\(threshold)|\(query)"
        if let hit = memo.get(key) { return hit.value }
        let found = computeBestMatch(query, threshold: threshold) ?? phoneticMatch(query, threshold: threshold)
        memo.set(key, found)
        return found
    }

    /// «прийв» → Brave: same consonants, one app only, a short name (one or two words), never for strict callers.
    private func phoneticMatch(_ query: String, threshold: Double) -> AppMatch? {
        guard EntityDictionary.phoneticScore >= threshold else { return nil }
        let words = FuzzyMatcher.normalize(query).split(separator: " ")
        // Every word must carry sound of its own: «Safari и» is not a name, «и» only vanished from the key.
        guard (1...2).contains(words.count), words.allSatisfy({ EntityDictionary.key(String($0)).count >= 2 }),
              !words.contains(where: { EntityDictionary.looksLikeRussianWord(String($0)) }) else { return nil }
        let k = EntityDictionary.key(query)
        guard k.count >= 3, let hits = phoneticIndex[k], hits.count == 1, let i = hits.first else { return nil }
        return AppMatch(app: entries[i], matchedAlias: query, score: EntityDictionary.phoneticScore)
    }

    private func computeBestMatch(_ query: String, threshold: Double) -> AppMatch? {
        let normQuery = FuzzyMatcher.normalize(query)
        guard !normQuery.isEmpty else { return nil }
        if let i = exactIndex[normQuery] {
            return AppMatch(app: entries[aliasIndex[i].appIndex], matchedAlias: aliasIndex[i].rawAlias, score: 1.0)
        }
        let translitQuery = FuzzyMatcher.transliterateCyrillicToLatin(normQuery)
        let hasTranslit = translitQuery != normQuery
        let q = normQuery.unicodeScalars.map(\.value)
        let tq = translitQuery.unicodeScalars.map(\.value)
        let prefixA = normQuery + " "
        let prefixB = translitQuery + " "
        // score ≥ threshold ⇔ distance ≤ (1 − threshold)·length: longer distances are cut off early, never computed in full.
        let tThreshold = threshold / 0.98

        var best: AppMatch?
        for (i, item) in aliasIndex.enumerated() {
            let a = aliasScalars[i]
            var score = 0.0
            let maxLen = max(q.count, a.count)
            let limit = Int((1.0 - threshold) * Double(maxLen) + 1e-9)
            if abs(q.count - a.count) <= limit, let d = FuzzyMatcher.boundedDistance(q, a, limit: limit) {
                score = max(0.0, 1.0 - Double(d) / Double(maxLen))
            }
            if hasTranslit, tThreshold <= 1.0 {
                let tMax = max(tq.count, a.count)
                let tLimit = Int((1.0 - tThreshold) * Double(tMax) + 1e-9)
                if abs(tq.count - a.count) <= tLimit, let d = FuzzyMatcher.boundedDistance(tq, a, limit: tLimit) {
                    score = max(score, max(0.0, 1.0 - Double(d) / Double(tMax)) * 0.98)
                }
            }
            // Prefix bonus when query is a full word prefix of a multi-word app name (e.g. "brave" -> "brave browser")
            if item.normalized.hasPrefix(prefixA) || item.normalized.hasPrefix(prefixB) {
                score = max(score, 0.96)
            }
            if score >= threshold, best.map({ score > $0.score }) ?? true {
                best = AppMatch(app: entries[item.appIndex], matchedAlias: item.rawAlias, score: score)
            }
        }
        return best
    }
}

final class MatchMemo: @unchecked Sendable {
    struct Slot { let value: AppMatch? }
    private let lock = NSLock()
    private var table: [String: Slot] = [:]
    func get(_ key: String) -> Slot? { lock.lock(); defer { lock.unlock() }; return table[key] }
    func set(_ key: String, _ value: AppMatch?) {
        lock.lock()
        if table.count > 8192 { table.removeAll(keepingCapacity: true) }
        table[key] = Slot(value: value)
        lock.unlock()
    }
}

public enum FuzzyMatcher {
    public static func normalize(_ input: String) -> String {
        let lowered = input.lowercased()
            .replacingOccurrences(of: "ё", with: "е")
            .replacingOccurrences(of: "«", with: " ")
            .replacingOccurrences(of: "»", with: " ")
            .replacingOccurrences(of: "\"", with: " ")
            .replacingOccurrences(of: "'", with: " ")
        let allowed = lowered.unicodeScalars.map { scalar -> Character in
            if CharacterSet.alphanumerics.contains(scalar) || scalar == "@" || scalar == "." || scalar == "-" {
                return Character(scalar)
            }
            return " "
        }
        return String(allowed)
            .split(whereSeparator: { $0.isWhitespace })
            .joined(separator: " ")
    }

    public static func similarity(_ a: String, _ b: String) -> Double {
        if a == b { return 1.0 }
        let lhs = Array(a)
        let rhs = Array(b)
        let maxLen = max(lhs.count, rhs.count)
        guard maxLen > 0 else { return 0.0 }
        let dist = damerauLevenshtein(lhs, rhs)
        return max(0.0, 1.0 - Double(dist) / Double(maxLen))
    }

    /// Edit distance (insert, delete, replace, swap of neighbours) that gives up as soon as it is certain to exceed `limit`.
    public static func boundedDistance(_ a: [UInt32], _ b: [UInt32], limit: Int) -> Int? {
        let m = a.count, n = b.count
        if m == 0 { return n <= limit ? n : nil }
        if n == 0 { return m <= limit ? m : nil }
        if abs(m - n) > limit { return nil }
        var prev2 = [Int](repeating: 0, count: n + 1)
        var prev = Array(0...n)
        var cur = [Int](repeating: 0, count: n + 1)
        for i in 1...m {
            cur[0] = i
            var rowMin = i
            let ai = a[i - 1]
            for j in 1...n {
                let cost = ai == b[j - 1] ? 0 : 1
                var v = min(prev[j] + 1, cur[j - 1] + 1, prev[j - 1] + cost)
                if i > 1, j > 1, ai == b[j - 2], a[i - 2] == b[j - 1] { v = min(v, prev2[j - 2] + 1) }
                cur[j] = v
                if v < rowMin { rowMin = v }
            }
            if rowMin > limit { return nil }
            swap(&prev2, &prev)       // prev2 ← row i−1
            swap(&prev, &cur)         // prev ← row i
        }
        return prev[n] <= limit ? prev[n] : nil
    }

    /// Two words that differ by at most one slip (a letter more, less, different, or two neighbours swapped).
    public static func withinOne(_ a: String, _ b: String) -> Bool {
        if a == b { return true }
        return boundedDistance(a.unicodeScalars.map(\.value), b.unicodeScalars.map(\.value), limit: 1) != nil
    }

    public static func damerauLevenshtein(_ a: [Character], _ b: [Character]) -> Int {
        let m = a.count
        let n = b.count
        if m == 0 { return n }
        if n == 0 { return m }

        var dp = Array(repeating: Array(repeating: 0, count: n + 1), count: m + 1)
        for i in 0...m { dp[i][0] = i }
        for j in 0...n { dp[0][j] = j }

        for i in 1...m {
            for j in 1...n {
                let cost = a[i - 1] == b[j - 1] ? 0 : 1
                var best = min(
                    dp[i - 1][j] + 1,
                    min(dp[i][j - 1] + 1, dp[i - 1][j - 1] + cost)
                )
                if i > 1 && j > 1 && a[i - 1] == b[j - 2] && a[i - 2] == b[j - 1] {
                    best = min(best, dp[i - 2][j - 2] + 1)
                }
                dp[i][j] = best
            }
        }
        return dp[m][n]
    }

    public static func transliterateCyrillicToLatin(_ text: String) -> String {
        let map: [Character: String] = [
            "а": "a", "б": "b", "в": "v", "г": "g", "д": "d", "е": "e", "ё": "e",
            "ж": "zh", "з": "z", "и": "i", "й": "y", "к": "k", "л": "l", "м": "m",
            "н": "n", "о": "o", "п": "p", "р": "r", "с": "s", "т": "t", "у": "u",
            "ф": "f", "х": "h", "ц": "ts", "ч": "ch", "ш": "sh", "щ": "shch",
            "ъ": "", "ы": "y", "ь": "", "э": "e", "ю": "yu", "я": "ya",
        ]
        var out = String()
        out.reserveCapacity(text.count)
        for ch in text {
            if let mapped = map[ch] {
                out.append(mapped)
            } else {
                out.append(ch)
            }
        }
        return out
    }
}

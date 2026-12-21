import Foundation

/// App names as the ear hears them. Parakeet writes «прийв» for Brave and «джемини» for Gemini: the letters differ,
/// the consonants do not. Used only where an app is expected (AppCatalog.bestMatch), never on dictated text,
/// and only after the ordinary fuzzy match found nothing.
public final class EntityDictionary: Sendable {
    public static let shared = EntityDictionary()

    static let learnedKey = "skydrive.entities.learned"
    static let phoneticScore = 0.82
    static let learnedScore = 0.95

    private struct State {
        var learned: [String: String]
        var pending: (heard: String, at: Date)?
    }
    /// `UserDefaults` is not marked `Sendable` on every SDK, so it is kept behind the same lock type as the rest.
    private let defaults: Guarded<UserDefaults>
    private let state: Guarded<State>

    public init(defaults: UserDefaults = .standard) {
        self.defaults = Guarded(defaults)
        self.state = Guarded(State(learned: defaults.dictionary(forKey: Self.learnedKey) as? [String: String] ?? [:], pending: nil))
    }

    /// A correction the user taught by repeating: «открой прийвер» failed, «открой Brave» right after worked.
    public func learnedBundleID(for query: String) -> String? {
        let k = FuzzyMatcher.normalize(query)
        return state.withLock { $0.learned[k] }
    }

    public var learnedCount: Int { state.withLock { $0.learned.count } }

    public func forgetAll() {
        state.withLock { $0.learned.removeAll() }
        defaults.withLock { $0.removeObject(forKey: Self.learnedKey) }
    }

    /// «первую», «новой», «следующий»: ordinary Russian words with a case ending are words, not a misheard brand.
    static let inflected = SafeRegex.make(
        pattern: #"[а-яё]{2,}(?:ую|юю|ой|ей|ый|ий|ая|яя|ое|ее|ые|ие|ого|его|ому|ему|ых|их|ым|им|ть|ться|ся|ешь|ет|ут|ют|ем|ом|ам|ям|ах|ях|ами|ями|ов|ев|ию|ия)$"#,
        options: .caseInsensitive)

    public static func looksLikeRussianWord(_ word: String) -> Bool {
        let w = word.lowercased()
        guard w.count >= 5 else { return false }     // «хром», «тим» are names often enough
        return inflected.firstMatch(in: w, range: NSRange(location: 0, length: (w as NSString).length)) != nil
    }

    // MARK: phonetic key

    /// Consonants only, voiced and voiceless merged, repeats collapsed: «Brave», «брейв», «прийв» → «PRF».
    public static func key(_ raw: String) -> String {
        let latin = Array(FuzzyMatcher.transliterateCyrillicToLatin(FuzzyMatcher.normalize(raw)).filter { $0.isLetter || $0.isNumber })
        var out: [Character] = []
        func put(_ c: Character) { if out.last != c { out.append(c) } }
        func at(_ i: Int) -> Character? { i < latin.count ? latin[i] : nil }
        func soft(_ c: Character?) -> Bool { c == "e" || c == "i" || c == "y" }
        func vowel(_ c: Character?) -> Bool { guard let c else { return false }; return "aeiouy".contains(c) }
        var i = 0
        while i < latin.count {
            let c = latin[i], n = at(i + 1)
            let three = String(latin[i..<min(i + 3, latin.count)])
            let two = String(latin[i..<min(i + 2, latin.count)])
            if three == "dzh" { put("J"); i += 3; continue }
            if three == "sch" { put("Ш"); i += 3; continue }
            if two == "sh" || two == "zh" { put("Ш"); i += 2; continue }
            if two == "ch" || two == "ck" || two == "qu" || two == "kh" { put("K"); i += 2; continue }
            if two == "ph" || two == "wh" { put("F"); i += 2; continue }
            if two == "th" { put("T"); i += 2; continue }
            if two == "ts" { put("T"); put("S"); i += 2; continue }
            if c == "t", n == "i", vowel(at(i + 2)) { put("Ш"); i += 2; continue }    // -tion
            switch c {
            case "b", "p": put("P")
            case "v", "f", "w": put("F")
            case "d", "t": put("T")
            case "g": put(soft(n) ? "J" : "K")
            case "c": put(soft(n) ? "S" : "K")
            case "k", "h", "q": put("K")
            case "x": put("K"); put("S")
            case "z", "s": put("S")
            case "j": put("J")
            case "r": put("R")
            case "l": put("L")
            case "m": put("M")
            case "n": put("N")
            case let d where d.isNumber: put(d)
            default: break            // vowels, й, soft signs
            }
            i += 1
        }
        return String(out)
    }

    /// Edit distance ≤ 1 between two short keys.
    static func near(_ a: String, _ b: String) -> Bool {
        if a == b { return true }
        let x = Array(a), y = Array(b)
        guard abs(x.count - y.count) <= 1 else { return false }
        return FuzzyMatcher.damerauLevenshtein(x, y) <= 1
    }

    // MARK: learning

    static let appVerb = SafeRegex.make(
        pattern: #"^(?:(?:ну|пожалуйста|давай|слушай)\s+)*(?:открой|откройте|запусти|включи|скрой|спрячь|покажи|переключись\s+на|перейди\s+в|open|launch)\s+(?:(?:пожалуйста|мне)\s+)*(.{2,32}?)[\s.!?]*$"#,
        options: .caseInsensitive)

    static func appPhrase(_ text: String) -> String? {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let ns = t as NSString
        guard let m = appVerb.firstMatch(in: t, range: NSRange(location: 0, length: ns.length)) else { return nil }
        let phrase = FuzzyMatcher.normalize(ns.substring(with: m.range(at: 1)))
        return phrase.split(separator: " ").count <= 3 ? phrase : nil
    }

    /// Called for every finished run. Learns «heard → app» only from a failed «открой X» followed within a minute
    /// by a successful open of an app whose name sounds almost the same.
    public func observe(_ outcome: ExecutionOutcome, catalog: AppCatalog, now: Date = Date()) {
        // Only a plain «открой X»: one step that opened one app. A hide, or one step of a compound task, teaches nothing.
        let opened: AppEntry? = {
            guard let steps = outcome.plan?.steps, steps.count == 1, case .openApp(let a) = steps[0].action else { return nil }
            return a
        }()
        let heard = Self.appPhrase(outcome.trace.inputText)
        if outcome.trace.status == .succeeded, let app = opened {
            let previous: String? = state.withLock { s in
                defer { s.pending = nil }
                guard let p = s.pending, now.timeIntervalSince(p.at) < 60 else { return nil }
                return p.heard
            }
            guard let previous, previous != heard, catalog.bestMatch(for: previous, threshold: 0.72) == nil else { return }
            let aliases = [app.englishName, app.localizedName] + app.aliases
            let k = Self.key(previous)
            guard k.count >= 3, aliases.contains(where: { Self.near(Self.key($0), k) }) else { return }
            let snapshot: [String: String] = state.withLock { s in s.learned[previous] = app.bundleID; return s.learned }
            defaults.withLock { $0.set(snapshot, forKey: Self.learnedKey) }
            return
        }
        // An «открой X» that opened nothing: remember what was heard for the next turn.
        if let heard, opened == nil || outcome.trace.status != .succeeded {
            state.withLock { $0.pending = (heard, now) }
        }
    }
}

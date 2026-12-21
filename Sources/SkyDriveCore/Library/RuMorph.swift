import Foundation

/// One word of an utterance: original text (edge punctuation trimmed), lowercase form and a crude stem.
public struct Token: Sendable, Equatable {
    public let raw: String
    public let norm: String
    public let stem: String

    public init(raw: String) {
        self.raw = raw
        self.norm = RuMorph.normalizeWord(raw)
        self.stem = RuMorph.stem(self.norm)
    }
}

/// Tiny Russian/English text helpers: tokenizer, light stemmer, number words.
public enum RuMorph {
    private static let edgeChars = CharacterSet(charactersIn: " \t\n\r,.!?;:«»\"'“”„()[]{}…—–")

    public static func normalizeWord(_ raw: String) -> String {
        raw.lowercased().replacingOccurrences(of: "ё", with: "е")
    }

    public static func tokenize(_ text: String) -> [Token] {
        var out: [Token] = []
        for piece in text.split(whereSeparator: { $0.isWhitespace }) {
            // keep "@3", "c++", "apple.com", "50%", "cmd+s"; trim sentence punctuation from the edges only
            var s = String(piece).trimmingCharacters(in: edgeChars)
            if s.isEmpty { continue }
            if s.hasSuffix(",") || s.hasSuffix(";") { s.removeLast() }
            if s.isEmpty { continue }
            out.append(Token(raw: s))
        }
        return out
    }

    private static let suffixes: [String] = {
        let list = [
            "ировать", "ироваться", "ывать", "ивать", "овать", "ироваться", "ется", "ются", "ешься", "ишься",
            "ойте", "айте", "яйте", "ейте", "ывай", "ивай", "ться", "ать", "ять", "еть", "ить", "уть", "ыть", "оть",
            "ешь", "ишь", "ите", "ете", "ают", "яют", "ует", "уют", "ает", "яет", "ите", "ыми", "ими",
            "ого", "его", "ому", "ему", "ой", "ай", "яй", "ей", "ая", "яя", "ую", "юю", "ое", "ее", "ые", "ие",
            "ых", "их", "ом", "ем", "ам", "ям", "ах", "ях", "ов", "ев", "ий", "ый", "ия", "ию", "ью", "ие",
            "ь", "а", "я", "о", "е", "и", "ы", "у", "ю", "й",
        ]
        return Array(Set(list)).sorted { $0.count > $1.count }
    }()

    private static func isCyrillic(_ c: Character) -> Bool {
        guard let u = c.unicodeScalars.first else { return false }
        return (0x0430...0x044F).contains(u.value) || u.value == 0x0451
    }

    public static func stem(_ word: String) -> String {
        let chars = Array(word)
        guard chars.count >= 5, chars.allSatisfy(isCyrillic) else { return word }
        for suffix in suffixes where word.hasSuffix(suffix) && chars.count - suffix.count >= 3 {
            return String(word.dropLast(suffix.count))
        }
        return word
    }

    private static let caseEndings = ["ами", "ями", "ом", "ем", "ой", "ей", "ах", "ях", "ов", "ев", "а", "я", "у", "ю", "е", "ы", "и", "о", "ь"]

    /// Strips one Russian case ending (ютубом → ютуб, карте → карт).
    public static func caseStem(_ word: String) -> String {
        let chars = Array(word)
        guard chars.count >= 4, chars.allSatisfy(isCyrillic) else { return word }
        for e in caseEndings where word.hasSuffix(e) && chars.count - e.count >= 3 { return String(word.dropLast(e.count)) }
        return word
    }

    /// Words that are each other's opposite and sit one or two letters apart («включи» / «выключи», «открой» / «закрой»).
    /// A typo tolerance must never turn one into the other. Longest prefix first.
    private static let poles: [(prefix: String, group: Int, positive: Bool)] = [
        ("выключ", 1, false), ("включ", 1, true), ("отключ", 1, false), ("подключ", 1, true),
        ("выруб", 1, false), ("вруб", 1, true), ("выкл", 1, false), ("вкл", 1, true),
        ("закр", 2, false), ("откр", 2, true),
        ("убав", 3, false), ("добав", 3, true), ("убер", 3, false), ("увелич", 4, true), ("уменьш", 4, false),
        ("заблок", 5, false), ("разблок", 5, true), ("запрет", 6, false), ("запрещ", 6, false), ("разреш", 6, true),
        ("останов", 7, false), ("запуст", 7, true), ("сверн", 8, false), ("разверн", 8, true),
        ("скро", 9, false), ("покаж", 9, true), ("опуст", 10, false), ("подним", 10, true),
        ("громч", 11, true), ("тише", 11, false), ("темн", 12, false), ("тёмн", 12, false), ("светл", 12, true),
    ]

    /// (group, positive) of a word that has an opposite; nil for all other words.
    public static func pole(of norm: String) -> (group: Int, positive: Bool)? {
        var best: (prefix: String, group: Int, positive: Bool)?
        for p in poles where norm.hasPrefix(p.prefix) {
            if best.map({ p.prefix.count > $0.prefix.count }) ?? true { best = p }
        }
        return best.map { ($0.group, $0.positive) }
    }

    /// Quality (0...1) of matching a literal pattern word against an input token; nil when different.
    public static func literalQuality(pattern: Token, input: Token) -> Double? {
        if pattern.norm == input.norm { return 1.0 }
        // Opposites are never «a typo of» each other.
        if let a = pole(of: pattern.norm), let b = pole(of: input.norm), a.group == b.group, a.positive != b.positive { return nil }
        let pc = pattern.norm.count
        let ic = input.norm.count
        if pc >= 5, ic >= 5, pattern.stem == input.stem, pattern.stem.count >= 4 { return 0.97 }
        if pc >= 6, ic >= 6, abs(pc - ic) <= 1,
           sameInitial(pattern.norm.first, input.norm.first),
           FuzzyMatcher.withinOne(pattern.norm, input.norm) {
            return 0.9
        }
        return nil
    }

    /// Same first letter, or the pair that unstressed speech mixes up («аткрой» for «открой», «ипочта» for «епочта»).
    public static func sameInitial(_ a: Character?, _ b: Character?) -> Bool {
        guard let a, let b else { return false }
        if a == b { return true }
        let pair = String([a, b].sorted())
        return pair == "ао" || pair == "еи"
    }
}

/// Russian/English number words → Int (0...999_999).
public enum NumberWords {
    private static let units: [String: Int] = [
        "ноль": 0, "нуль": 0, "zero": 0,
        "один": 1, "одна": 1, "одно": 1, "одну": 1, "one": 1,
        "два": 2, "две": 2, "two": 2, "три": 3, "three": 3, "четыре": 4, "four": 4,
        "пять": 5, "five": 5, "шесть": 6, "six": 6, "семь": 7, "seven": 7, "восемь": 8, "eight": 8,
        "девять": 9, "nine": 9, "десять": 10, "ten": 10, "одиннадцать": 11, "eleven": 11,
        "двенадцать": 12, "twelve": 12, "тринадцать": 13, "четырнадцать": 14, "пятнадцать": 15,
        "шестнадцать": 16, "семнадцать": 17, "восемнадцать": 18, "девятнадцать": 19,
    ]
    private static let tens: [String: Int] = [
        "двадцать": 20, "twenty": 20, "тридцать": 30, "thirty": 30, "сорок": 40, "forty": 40,
        "пятьдесят": 50, "fifty": 50, "шестьдесят": 60, "sixty": 60, "семьдесят": 70, "seventy": 70,
        "восемьдесят": 80, "eighty": 80, "девяносто": 90, "ninety": 90,
    ]
    private static let hundreds: [String: Int] = [
        "сто": 100, "hundred": 100, "двести": 200, "триста": 300, "четыреста": 400, "пятьсот": 500,
        "шестьсот": 600, "семьсот": 700, "восемьсот": 800, "девятьсот": 900,
    ]
    private static let thousands: Set<String> = ["тысяча", "тысячи", "тысяч", "thousand"]

    /// «первую», «третья», «пятого»: ordinals 1…10 in the common cases of all genders.
    private static let ordinals: [String: Int] = {
        var out: [String: Int] = [:]
        let regular = ["ый", "ий", "ая", "ую", "ое", "ого", "ом", "ой", "ые", "ых", "ым", "ыми", "яя", "юю", "ее", "его", "ем", "ей"]
        let stems: [(String, Int)] = [("перв", 1), ("втор", 2), ("четвёрт", 4), ("четверт", 4), ("пят", 5), ("шест", 6),
                                      ("седьм", 7), ("восьм", 8), ("девят", 9), ("десят", 10)]
        for (st, n) in stems { for e in regular { out[st + e] = n } }
        for e in ["ий", "ья", "ью", "ье", "ьего", "ьем", "ьей", "ьи", "ьих"] { out["трет" + e] = 3 }
        for (w, n) in [("first", 1), ("second", 2), ("third", 3), ("fourth", 4), ("fifth", 5), ("sixth", 6),
                       ("seventh", 7), ("eighth", 8), ("ninth", 9), ("tenth", 10), ("1st", 1), ("2nd", 2), ("3rd", 3)] { out[w] = n }
        return out
    }()

    static func ordinal(_ token: Token) -> Int? { ordinals[token.norm] }

    /// «пятнацать» → «пятнадцать»: a long number word with one slip is still that number word.
    private static func canonicalNumberWord(_ w: String) -> String {
        if units[w] != nil || tens[w] != nil || hundreds[w] != nil || thousands.contains(w) { return w }
        guard w.count >= 6, w.unicodeScalars.allSatisfy({ (0x0400...0x04FF).contains($0.value) }) else { return w }
        for key in Array(units.keys) + Array(tens.keys) + Array(hundreds.keys) where key.count >= 6 && abs(key.count - w.count) <= 1 && key.first == w.first {
            if FuzzyMatcher.withinOne(key, w) { return key }
        }
        return w
    }

    /// Parses digits ("50", "50%", "1000") or number words at the start of `tokens`.
    public static func parse(_ tokens: ArraySlice<Token>) -> (value: Int, used: Int)? {
        guard let first = tokens.first else { return nil }
        let digits = first.norm.trimmingCharacters(in: CharacterSet(charactersIn: "%"))
        if !digits.isEmpty, digits.allSatisfy({ $0.isASCII && $0.isNumber }), let v = Int(digits) {
            return (v, 1)
        }
        if let n = ordinals[first.norm] { return (n, 1) }
        var total = 0
        var chunk = 0
        var used = 0
        var sawAny = false
        var index = tokens.startIndex
        while index < tokens.endIndex {
            let w = canonicalNumberWord(tokens[index].norm)
            if let v = hundreds[w] { chunk += v }
            else if let v = tens[w] { chunk += v }
            else if let v = units[w] { chunk += v }
            else if thousands.contains(w) {
                total += (chunk == 0 ? 1 : chunk) * 1000
                chunk = 0
            } else if w == "и", sawAny {
                break
            } else {
                break
            }
            sawAny = true
            used += 1
            index += 1
        }
        guard sawAny else { return nil }
        return (total + chunk, used)
    }
}

import Foundation

public enum SelfCorrectionResult: Sendable, Equatable {
    /// No self-correction detected; pass phrase through as-is.
    case unchanged(String)
    /// Phrase contained a self-correction (e.g. "открой Brave… нет, Safari") resolved to `resolvedText`.
    case corrected(original: String, resolvedText: String, marker: String)
    /// Phrase explicitly aborted the command (e.g. "открой Brave… нет, отмена").
    case aborted(original: String, marker: String)
}

/// Resolves Russian spoken self-corrections and detects incomplete phrases before routing.
/// Used identically for both voice recognition output and keyboard input.
public enum SpeechTextProcessor {
    private static let abortKeywords: Set<String> = [
        "отмена", "отмени", "отменить", "стоп", "не надо", "забудь", "отбой", "ничего", "cancel", "stop",
    ]

    private static let standaloneAbort: Set<String> = [
        "отмена", "отбой", "стоп", "не надо", "не нужно", "ничего не делай", "отмени команду",
        "отмени эту команду", "я передумал", "я передумала", "стой", "стоп", "stop", "отмени", "cancel", "cancel that", "never mind", "nevermind",
    ]

    // Anchored cancellation with spoken restarts: never match markers inside a search/title.
    private static let restatedAbort = SafeRegex.make(pattern: #"^(?:(?:ой|нет|ладно|погоди|подожди|пожалуйста)[,\s]+){0,3}(?:отмена|отбой|стоп|я\s+передумал[аи]?|cancel\s+that)(?:[,\s]+(?:ничего\s+не\s+(?:делай|открывай|запускай|меняй)|не\s+надо|пожалуйста|please))?[.!?…]*$"#, options: .caseInsensitive)

    /// Leading action verb prefixes that are inherited when a self-correction only replaces the target.
    /// Example: "открой Brave, нет, Safari" -> prefix "открой " + "Safari" = "открой Safari".
    private static let leadingVerbPatterns: [String] = [
        #"^(открой\s+папку)[,\s]+"#,
        #"^(открой\s+настройки)[,\s]+"#,
        #"^(открой\s+в\s+\S+\s+youtube\s+и\s+найди)[,\s]+"#,
        #"^(открой\s+в\s+\S+\s+google\s+и\s+найди)[,\s]+"#,
        #"^(открой\s+в\s+\S+\s+github\s+и\s+найди)[,\s]+"#,
        #"^(открой\s+в)[,\s]+"#,
        #"^(найди\s+на\s+youtube|найди\s+на\s+ютубе|найди\s+в\s+гугле|найди\s+в\s+википедии|найди\s+на\s+карте)[,\s]+"#,
        #"^(открой|откой|запусти|переключись\s+на|переключи\s+на|скрой|спрячь|сверни|покажи|нажми|кликни)[,\s]+"#,
    ]

    private static let standaloneActionStarts: [String] = [
        "открой", "откой", "запусти", "переключись", "переключи", "скрой", "спрячь", "сверни",
        "покажи", "найди", "поищи", "ищи", "нажми", "кликни", "снимок", "текущая", "какая",
        "новое", "open", "launch", "hide", "click",
    ]

    private static let conditionalWords: Set<String> = ["если", "когда", "пока", "потому", "боюсь", "вдруг", "чтобы", "ли", "если бы", "хотя"]

    /// Regex matching self-correction pivot phrases mid-utterance.
    /// Captures: (1) before pivot, (2) pivot marker, (3) after pivot.
    private static let correctionRegex: NSRegularExpression = {
        let pattern = #"^(.+?)(?:[\s,.\-…!?]+)(а\s+нет|нет|ой|точнее|вернее|не\s+то|вместо\s+этого|подожди|стой|стоп)(?:[\s,.\-…!?]+)(.+)$"#
        return SafeRegex.make(pattern: pattern, options: [.caseInsensitive])
    }()

    /// Trailing self-correction abort without replacement target: "открой Brave, нет" / "открой Brave, отмена".
    private static let trailingAbortRegex: NSRegularExpression = {
        let pattern = #"^(.+?)(?:[\s,.\-…!?]+)(отмена|отмени|не\s+надо|забудь|отбой|стоп|а\s+нет)$"#
        return SafeRegex.make(pattern: pattern, options: [.caseInsensitive])
    }()

    /// The assistant's name on its own is a request to listen, never to open an app.
    static func isAddressOnly(_ raw: String) -> Bool {
        guard raw.utf8.count < 80 else { return false }
        return raw.wholeMatch(of: /(?i)\s*(?:(?:эй|hey)[,\s]+)?(?:скай ?дайв|скай ?драйв|скай|skynt|skydive|skydrive)[,!?\s.…—]*/) != nil
    }

    /// Only an address at the very start. Quoted payloads and app names elsewhere stay verbatim.
    static func withoutAddress(_ raw: String) -> String {
        // Do not backtrack from «Скай Дайв» to «Скай» and treat «Дайв» as a command.
        if isAddressOnly(raw) { return raw }
        guard let m = raw.firstMatch(of: /(?i)^\s*(?:(?:эй|hey)[,\s]+)?(?:скай ?дайв|скай ?драйв|скай|skynt|skydive|skydrive)[,!\s.…—]+(?=\S)/) else { return raw }
        return String(raw[m.range.upperBound...])
    }

    public static func resolveSelfCorrection(_ raw: String) -> SelfCorrectionResult {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return .unchanged(trimmed) }

        // A whole-utterance withdrawal is not an unknown request to send to a model.
        // Keep opaque payloads such as «найди слово отмена» untouched.
        let stop = trimmed.trimmingCharacters(in: CharacterSet(charactersIn: " .,!?…")).lowercased()
        let first = stop.prefix { !$0.isWhitespace && $0 != "," }
        let mayRestate = ["ой", "нет", "ладно", "погоди", "подожди", "пожалуйста", "отмена", "отбой", "стоп", "я", "cancel"].contains(String(first))
        if standaloneAbort.contains(stop) || (mayRestate && restatedAbort.firstMatch(in: trimmed, range: NSRange(trimmed.startIndex..., in: trimmed)) != nil) { return .aborted(original: trimmed, marker: stop) }

        // Handle repeated self-corrections iteratively ("открой Brave, нет, Chrome, ой, Safari")
        var current = trimmed
        var lastMarker: String?

        for _ in 0..<4 {
            let ns = current as NSString
            let fullRange = NSRange(location: 0, length: ns.length)

            if let match = correctionRegex.firstMatch(in: current, options: [], range: fullRange),
               !quotedMarker(in: current, range: match.range(at: 2)) {
                let before = ns.substring(with: match.range(at: 1)).trimmingCharacters(in: CharacterSet(charactersIn: " ,.…!?-"))
                let marker = ns.substring(with: match.range(at: 2)).lowercased()
                var after = ns.substring(with: match.range(at: 3)).trimmingCharacters(in: CharacterSet(charactersIn: " ,.…!?-"))
                guard !before.isEmpty, !after.isEmpty else { break }
                // «если интернета нет, перезагрузи мак» — «нет» here is part of a condition, not a correction.
                let beforeWords = Set(FuzzyMatcher.normalize(before).split(separator: " ").map(String.init))
                if !beforeWords.isDisjoint(with: conditionalWords) { break }
                // «ой», «стой», «подожди» are corrections only when the speaker paused: a comma or a dash before them
                // («включи песню ой мороз мороз» is a song).
                let gap = ns.substring(with: NSRange(location: match.range(at: 1).upperBound, length: match.range(at: 2).location - match.range(at: 1).upperBound))
                let timerCorrection = beforeWords.contains("таймер") && after.lowercased().hasPrefix("на ")
                if ["ой", "стой", "стоп", "подожди"].contains(marker), !timerCorrection,
                   !gap.contains(where: { ",.-…!?".contains($0) }) { break }

                if after.lowercased().hasPrefix("лучше ") { after = String(after.dropFirst(6)).trimmingCharacters(in: .whitespaces) }
                let normAfter = FuzzyMatcher.normalize(after)
                if beforeWords.contains("таймер"), normAfter.hasPrefix("на ") {
                    let unit = FuzzyMatcher.normalize(before).split(separator: " ").map(String.init).last(where: { $0.hasPrefix("минут") || $0.hasPrefix("секунд") || $0.hasPrefix("час") })
                    let numberOnly = SpokenReminder.number(String(normAfter.dropFirst(3))) != nil
                    current = "поставь таймер " + after + (numberOnly ? unit.map { " " + $0 } ?? "" : "")
                    lastMarker = marker
                    continue
                }
                if abortKeywords.contains(normAfter) || abortKeywords.contains(where: { normAfter.hasPrefix($0 + " ") }) {
                    return .aborted(original: trimmed, marker: "\(marker) \(after)")
                }

                // If `after` starts with an explicit action verb, replace the whole utterance.
                let afterStartsWithVerb = standaloneActionStarts.contains { normAfter == $0 || normAfter.hasPrefix($0 + " ") }
                if afterStartsWithVerb {
                    current = after
                } else if let verbPrefix = extractLeadingVerbPrefix(from: before) {
                    current = "\(verbPrefix) \(after)"
                } else {
                    current = after
                }
                lastMarker = marker
                continue
            }

            if let abortMatch = trailingAbortRegex.firstMatch(in: current, options: [], range: fullRange),
               !quotedMarker(in: current, range: abortMatch.range(at: 2)),
               !namesWord(ns.substring(with: abortMatch.range(at: 1))) {
                let marker = ns.substring(with: abortMatch.range(at: 2)).lowercased()
                return .aborted(original: trimmed, marker: marker)
            }
            break
        }

        if let marker = lastMarker {
            return .corrected(original: trimmed, resolvedText: current, marker: marker)
        }
        return .unchanged(trimmed)
    }

    /// «найди слово отмена»: the marker is what is being searched or typed, not a withdrawal.
    private static let wordNouns: Set<String> = ["слово", "словом", "слова", "фразу", "фраза", "фразой", "текст", "word", "phrase"]
    private static func namesWord(_ before: String) -> Bool {
        let last = before.lowercased().split(whereSeparator: { $0.isWhitespace || $0 == "," }).last.map(String.init) ?? ""
        return wordNouns.contains(last)
    }

    private static func quotedMarker(in text: String, range: NSRange) -> Bool {
        guard text.contains("«") || text.contains("“") || text.unicodeScalars.contains(where: { $0.value == 34 }) else { return false }
        return Utterance(text).words.contains { $0.quoted && $0.start < NSMaxRange(range) && $0.end > range.location }
    }

    /// Detects whether an interim transcript is grammatically incomplete and must NOT trigger early execution.
    public static func isLikelyIncomplete(_ raw: String) -> Bool {
        if isAddressOnly(raw) { return true }
        let norm = FuzzyMatcher.normalize(raw.trimmingCharacters(in: .whitespacesAndNewlines.union(.punctuationCharacters)))
        if norm.isEmpty { return true }
        let tokens = norm.split(separator: " ").map(String.init)
        guard let last = tokens.last else { return true }

        // Trailing prepositions, conjunctions, or self-correction hesitation markers
        let danglingWords: Set<String> = [
            "в", "на", "и", "или", "про", "о", "об", "к", "для", "с", "из", "по",
            "открой", "запусти", "переключись", "найди", "поищи", "скрой", "покажи",
            "папку", "настройки", "ролик", "видео", "сайт", "кнопку",
            "нет", "ой", "точнее", "вернее", "подожди", "стой", "э", "эм", "ну",
            "чтобы", "что", "который", "которая", "которое", "которую", "а", "но", "потом", "затем", "где", "когда", "если",
        ]
        if danglingWords.contains(last) {
            return true
        }
        // "открой в Brave" or "открой в Brave YouTube" often precedes "и найди ..."
        if tokens.count >= 3 && tokens[0] == "открой" && tokens[1] == "в" && tokens.count <= 3 {
            return true
        }
        return false
    }

    /// Normalizes common Russian ASR phonetic spellings of Latin brand/site names before routing.
    /// Only where an app or site name stands: the user's own words are left as heard.
    /// «напечатай бриф про сафари»: after a dictation verb everything is the user's text.
    /// «создай папку Бриф на рабочем столе»: a folder, file or note name is the user's text too.
    static let dictationVerb = SafeRegex.make(
        pattern: #"\b(?:напечатай|напиши|впиши|введи|набери|запиши|продиктуй|скажи|ответь|допиши|вставь\s+текст)\b"#,
        options: .caseInsensitive)
    static let nameSlot = SafeRegex.make(
        pattern: #"\b(?:папк[уаеи]|файл|документ|заметк[уаи]|назови(?:\s+(?:е[её]|его))?|под\s+названием|с\s+именем|с\s+названием)\s+(?!(?:в|во|на)\s)(.+?)(?=\s+(?:в|во|на|и)\s|[,.!?]|$)"#,
        options: .caseInsensitive)

    /// Ranges (UTF-16) of the text that belong to the user and are never rewritten.
    static func protectedRanges(_ text: String) -> [NSRange] {
        let full = NSRange(location: 0, length: (text as NSString).length)
        var out: [NSRange] = []
        if let m = dictationVerb.firstMatch(in: text, range: full) {
            out.append(NSRange(location: m.range.location, length: full.length - m.range.location))
        }
        for m in nameSlot.matches(in: text, range: full) where m.range(at: 1).location != NSNotFound {
            out.append(m.range(at: 1))
        }
        return out
    }

    public static func normalizeASRPhonetics(_ text: String) -> String {
        let ns = text as NSString
        let guarded = protectedRanges(text).sorted { $0.location < $1.location }
        guard !guarded.isEmpty else { return fixNames(text) }
        // Rewrite only the stretches between the protected ranges.
        var out = ""
        var cursor = 0
        for r in guarded where r.location >= cursor {
            out += fixNames(ns.substring(with: NSRange(location: cursor, length: r.location - cursor)))
            out += ns.substring(with: r)
            cursor = r.location + r.length
        }
        if cursor < ns.length { out += fixNames(ns.substring(from: cursor)) }
        return out
    }

    private static func fixNames(_ text: String) -> String {
        guard !text.isEmpty else { return text }
        var s = text
        let replacements: [(pattern: String, replacement: String)] = [
            (#"\bвбр[еэи]й[вф]\b"#, "в Brave"),
            (#"\bв\s*бриф\b"#, "в Brave"),
            (#"\bбр[еэ]й[вф]\b"#, "Brave"),
            (#"\bбрейва\b"#, "Brave"),
            (#"\bбриф\b"#, "Brave"),
            (#"\bютуб[еа]?\b"#, "YouTube"),
            (#"\bютьюб[еа]?\b"#, "YouTube"),
            (#"\bсафари\b"#, "Safari"),
            (#"\bанриал\s+энджин\b"#, "Unreal Engine"),
            (#"\bанрил\s+энджин\b"#, "Unreal Engine"),
            (#"\bсвифт\s*юай\b"#, "SwiftUI"),
            (#"\bгит\s*ха[бп][еа]?\b"#, "GitHub"),
            (#"\bэппл\s+силикон\b"#, "Apple Silicon"),
            (#"\bэппл\s+ком\b"#, "apple.com"),
            (#"\bэпл\s+ком\b"#, "apple.com"),
            (#"\bфа[йи]ндер[еа]?\b"#, "Finder"),
            (#"\bфиндер[еа]?\b"#, "Finder"),
            (#"\bакс\s*терминатор\b"#, "AXTerminator"),
            (#"\bмакос\s+аксессибилити\b"#, "macOS Accessibility"),
        ]
        for (pattern, repl) in replacements {
            if let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) {
                let range = NSRange(location: 0, length: (s as NSString).length)
                s = regex.stringByReplacingMatches(in: s, options: [], range: range, withTemplate: repl)
            }
        }
        return s
    }

    private static func extractLeadingVerbPrefix(from text: String) -> String? {
        for pattern in leadingVerbPatterns {
            guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else { continue }
            let ns = text as NSString
            if let match = regex.firstMatch(in: text, options: [], range: NSRange(location: 0, length: ns.length)) {
                return ns.substring(with: match.range(at: 1))
            }
        }
        return nil
    }
}

import Foundation

/// A deliberately small local dialogue for installed applications. Never interprets arbitrary text,
/// clicks, shell commands or third-party content. The executor and its risk table remain authoritative.
struct LocalAppDialogue: Sendable {
    enum Verb: String { case open = "app.open", hide = "app.hide" }
    enum Decision {
        case reply(String, String)
        case apps([(Verb, AppEntry)])
    }

    private let aliases: [String: [AppEntry]]
    /// Ambiguous whole-word prefixes (e.g. Studio Blue / Studio Green) need clarification too.
    private let ambiguousPrefixes: [String: [AppEntry]]
    /// Legacy fuzzy normalization can erase punctuation (Notes vs Notes+); never pick its first hit.
    private let lossy: Set<String>
    init(_ catalog: AppCatalog) {
        var all: [String: [AppEntry]] = [:]
        for app in catalog.entries {
            for key in Set(([app.englishName, app.localizedName] + app.aliases).map(Self.key)) where !key.isEmpty {
                if all[key]?.contains(where: { $0.bundleID == app.bundleID }) != true {
                    all[key, default: []].append(app)
                }
            }
        }
        aliases = all
        var prefixes: [String: [String: AppEntry]] = [:]
        var byFuzzyName: [String: Set<String>] = [:]
        for (name, apps) in all {
            let fuzzyName = FuzzyMatcher.normalize(name)
            byFuzzyName[fuzzyName, default: []].formUnion(apps.map(\.bundleID))
            let words = name.split(separator: " ")
            guard words.count > 1 else { continue }
            for count in 1..<words.count {
                let key = words.prefix(count).joined(separator: " ")
                for app in apps { prefixes[key, default: [:]][app.bundleID] = app }
            }
        }
        ambiguousPrefixes = prefixes.filter { all[$0.key] == nil && $0.value.count > 1 }.mapValues { Array($0.values) }
        lossy = Set(all.keys.filter { (byFuzzyName[FuzzyMatcher.normalize($0)]?.count ?? 0) > 1 })

    }
    // Exact Unicode spelling, preserving punctuation in names such as "Notes+".
    private static func key(_ s: String) -> String {
        let trimmed = s.trimmingCharacters(in: .whitespacesAndNewlines)
        let quotes: [Character: Character] = ["«": "»", "“": "”", "\"": "\""]
        var name = trimmed[...]
        if name.count > 1, let f = name.first, quotes[f] != nil, name.last == quotes[f] { name = name.dropFirst().dropLast() }
        return name.precomposedStringWithCanonicalMapping.lowercased().replacingOccurrences(of: "ё", with: "е")
            .split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
    }

    private static func rx(_ s: String) -> NSRegularExpression { SafeRegex.make(pattern: s, options: .caseInsensitive) }
    // Kept as literal ICU patterns; scripts/check-dialogue-grammar.py tests these exact expressions.
    private static let politely = rx(#"^(?:(?:пожалуйста|слушай|ну|ладно|так|давай|please)[,\s]+){1,3}"#)
    private static let negative = rx(#"^(?:(?:только|лучше|пока|вообще)\s+)?(?:не\s+(?:открывай|открой|запускай|запусти|показывай|закрывай|закрой|прячь|скрывай|сворачивай)|не\s+(?:надо|стоит|нужно)\s+(?:открывать|запускать|скрывать|закрывать)|(?:don't|don’t|do\s+not|never)\s+(?:open|launch|hide|close))(?=\s|[,.;!?]|$)"#)
    private static let condition = rx(#"^(?:если|когда|if|when)\b.{0,160}\b(?:открой|запусти|скрой|спрячь|закрой|open|launch|hide|close)\b"#)
    private static let explain = rx(#"^(?:(?:подскажи|скажи)[,\s]+)?(?:как\s+(?:мне\s+|можно\s+)?(?:открыть|запустить|скрыть|спрятать)|how\s+(?:do\s+i|can\s+i|to)\s+(?:open|hide|launch))\s+(.+?)$"#)
    private static let ambiguous = rx(#"^(?:открой|запусти|закрой|спрячь|скрой|open|launch|close|hide)\s+(.+?)\s+(?:или|or)\s+(.+?)(?:,\s*(?:без\s+разницы|мне\s+(?:вс[её]\s+равно|без\s+разницы)|either\s+is\s+fine))?$"#)
    private static let frontedTarget = rx(#"^(выведи|верни|подними|убери|спрячь|отправь)(?:\s+мне)?(?:[,\s]+пожалуйста)?[,\s]+(.{1,70}?)\s+(на\s+экран|на\s+передний\s+план|на\s+задний\s+план|с\s+глаз)$"#)
    private static let qualifiedTime = rx(#"^(?:открой|запусти|скрой|спрячь|open|launch|hide)\s+(.{1,70}?)\s+(?:на\s+(?:минутку|минуту|секунду|секундочку|часик|час|\d+\s+(?:минут[уы]?|час(?:а|ов)?))|ненадолго|на\s+время|for\s+(?:a\s+)?(?:minute|moment|while)|через\s+(?:минуту|час))$"#)
    private static let scopeContrast = rx(#"^(?:закрой|скрой|спрячь|close|hide)\s+(?:окно|вкладку|window|tab)\s+.{1,80}?,?\s+(?:а\s+не|но\s+не|not|but\s+not)\s+.+$"#)
    private static let reverseHead = rx(#"^(.{1,70}?)\s+(?:мне\s+)?(?:на\s+передний\s+план|на\s+экран|на\s+задний\s+план|с\s+глаз)(?:[,\s]+пожалуйста)?$"#)
    private static let overview = rx(#"^(?:что\s+ты\s+умеешь\s+(?:локально|офлайн|без\s+(?:интернета|модели))|какие\s+(?:есть\s+)?(?:локальные\s+команды(?:\s+для\s+приложений)?|команды\s+для\s+приложений)|what\s+can\s+you\s+do\s+offline)$"#)
    private static let indirect = rx(#"^(?:(?:ты\s+)?не\s+(?:мог(?:ла)?\s+бы(?:\s+ты)?|трудно\s+ли)|не\s+подскажешь\s+ли)(?:\s+мне)?\s+(открыть|запустить|спрятать|скрыть)\s+(?:мне\s+)?(?:приложение\s+|программу\s+)?(.+?)$"#)
    private static let speakOpen = rx(#"^(?:(?:не\s+мог(?:ла)?\s+бы\s+ты|ты\s+не\s+мог(?:ла)?\s+бы|можешь|можно|сможешь|не\s+трудно)\s+(?:мне\s+)?(?:вернуть|вывести|показать)(?:\s+(?:мне|на\s+экран|на\s+передний\s+план))?|(?:верни|выведи|подними)(?:\s+мне)?\s+(?:на\s+экран|на\s+передний\s+план)|давай\s+перейд[её]м\s+в|перейд[её]м\s+в|(?:bring|put)\s+up|switch\s+me\s+to)(?:\s+(?:приложение|программу|the\s+app))?\s+(.+?)$"#)
    private static let speakHide = rx(#"^(?:(?:убери|спрячь|отправь)(?:\s+мне)?\s+(?:с\s+глаз|на\s+задний\s+план)|не\s+мог(?:ла)?\s+бы\s+ты\s+(?:спрятать|скрыть)|could\s+you\s+hide)(?:\s+(?:приложение|программу|the\s+app))?\s+(.+?)$"#)
    private static let direct = rx(#"^(открой|запусти|скрой|спрячь|open|launch|hide)(?:\s+(?:приложение|программу|the\s+app))?(?:\s+(.+?))?$"#)
    private static let splitSequence = rx(#"^(?:сначала\s+|first\s+)?(.+?)(?:\s*,\s*(?:а\s+|и\s+)?(?:затем|потом|then)\s+|\s+(?:а\s+|и\s+)?(?:затем|потом|then)\s+)(.+?)$"#)
    private static let trailingNegative = rx(#"(?:,|\s(?:но|but|и|and)\s)\s*(?:но\s+|but\s+)?(?:не\s+(?:открывай|запускай|закрывай|прячь|скрывай|трогай)|(?:don't|don’t|do\s+not)\s+(?:open|close|hide))(?=\s|[,.;!?]|$)"#)
    private static let tailPolite = rx(#"[, ]+\s*(?:пожалуйста|please)$"#)
    private static func groups(_ r: NSRegularExpression, _ s: String) -> [String]? {
        let ns = s as NSString
        guard let m = r.firstMatch(in: s, range: NSRange(location: 0, length: ns.length)) else { return nil }
        return (0..<m.numberOfRanges).map { m.range(at: $0).location == NSNotFound ? "" : ns.substring(with: m.range(at: $0)) }
    }
    private enum Clause {
        case app(Verb, AppEntry), reply(String, String)
    }
    private func resolve(_ verb: Verb, _ name: String, strict: Bool) -> Clause? {
        let key = Self.key(name)
        let matches = aliases[key] ?? ambiguousPrefixes[key] ?? []
        if matches.count == 1 { return .app(verb, matches[0]) }
        if matches.count > 1 {
            let names = Array(Set(matches.map(\.displayName))).sorted().prefix(3).joined(separator: ", ")
            return .reply("ambiguous", "У нескольких приложений совпало имя. Укажи полное название: \(names).")
        }
        return strict ? .reply("target", "Не узнал приложение. Укажи его точное название, как в папке «Программы».") : nil
    }
    private static let edges = CharacterSet(charactersIn: " \n\r\t.!?…")
    private static let simpleVerbs = Set(["открой","запусти","скрой","спрячь","open","launch","hide"])
    private static let heads = Set(["что","какие","what","закрой","close","пожалуйста","слушай","ну","ладно","так","давай","please","только","лучше","пока","вообще","не","do","don't","don’t","never","если","когда","if","when","подскажи","скажи","как","how","ты","можешь","можно","сможешь","верни","выведи","подними","перейдем","перейдём","bring","put","switch","убери","отправь","could","сначала","first"]).union(simpleVerbs)
    private func clause(_ s: String, includingCanonical: Bool) -> Clause? {
        if let g = Self.groups(Self.frontedTarget, s) {
            let opening = ["верни", "подними", "выведи"].contains(g[1].lowercased())
            let front = g[3].lowercased().hasPrefix("на экран") || g[3].lowercased().contains("передний")
            guard opening == front else { return .reply("target", "Показать приложение или убрать с экрана? Повтори с одним действием.") }
            return resolve(front ? .open : .hide, g[2], strict: true)
        }
        if let g = Self.groups(Self.indirect, s) {
            return resolve(["открыть", "запустить"].contains(g[1].lowercased()) ? .open : .hide, g[2], strict: true)
        }
        for (regex, verb) in [(Self.speakOpen, Verb.open), (Self.speakHide, Verb.hide)] {
            if let g = Self.groups(regex, s) { return resolve(verb, g[1], strict: true) }
        }
        if let g = Self.groups(Self.reverseHead, s), aliases[Self.key(g[1])] != nil {
            let lower = s.lowercased()
            return resolve(lower.contains("на задний план") || lower.contains("с глаз") ? .hide : .open, g[1], strict: true)
        }
        if let g = Self.groups(Self.direct, s) {
            let verb: Verb = ["скрой", "спрячь", "hide"].contains(g[1].lowercased()) ? .hide : .open
            if g[2].isEmpty || ["приложение", "программу", "the app"].contains(g[2].lowercased()) {
                return .reply("target", verb == .open ? "Какое приложение открыть?" : "Какое приложение скрыть?")
            }
            let words = s.lowercased().split(whereSeparator: { $0.isWhitespace })
            let explicitlyApp = words.count > 1 && ["приложение", "программу"].contains(String(words[1]))
            if let v = resolve(verb, g[2], strict: explicitlyApp) {
                if case .app = v, !includingCanonical, !lossy.contains(Self.key(g[2])) { return nil } // keep original fast route / risk decision
                return v
            }
        }
        return nil
    }

    func decision(_ raw: String) -> Decision? {
        // Ordinary search/dictation titles stay opaque; no parsing arbitrary payloads as instructions.
        guard !raw.isEmpty, raw.utf8.prefix(1025).count <= 1024 else { return nil }
        var s = raw.trimmingCharacters(in: Self.edges)
        if let match = s.wholeMatch(of: /(?i)(?:мне бы|давай в|давай откроем|давай|открой браузер|перейди в|переключись в|покажи мне приложение) +(.+)/),
           let choice = resolve(.open, String(match.1), strict: false) {
            switch choice {
            case .app(let verb, let app): return .apps([(verb,app)])
            case .reply(let kind, let text): return .reply(kind,text)
            }
        }
        let head = s.prefix { !$0.isWhitespace && $0 != "," }.lowercased()
        if Self.simpleVerbs.contains(head) {
            let target = Self.key(String(s.dropFirst(head.count)))
            if aliases[target]?.count == 1, !lossy.contains(target) { return nil }
        }
        let reverse = !Self.heads.contains(head)
        if reverse {
            let key = Self.key(s)
            if ambiguousPrefixes[key] != nil || (aliases[key]?.count ?? 0) > 1,
               case let .reply(kind, text)? = resolve(.open, s, strict: false) { return .reply(kind, text) }
            let tail = s.suffix(12).lowercased()
            guard tail.hasSuffix("экран") || tail.hasSuffix("план") || tail.hasSuffix("глаз") || tail.hasSuffix("пожалуйста"),
                  let g = Self.groups(Self.reverseHead, s), aliases[Self.key(g[1])] != nil else { return nil }
        }
        if let p = Self.groups(Self.politely, s) { s.removeFirst(p[0].count) }
        if let p = Self.groups(Self.tailPolite, s) { s.removeLast(p[0].count) }
        if Self.groups(Self.overview, s) != nil {
            return .reply("help", "Без модели я могу открыть или спрятать приложение. Скажи «открой Заметки», «спрячь Калькулятор» или назови два шага через «затем».")
        }
        if Self.groups(Self.negative, s) != nil { return .reply("negated", "Понял, ничего не меняю.") }
        if Self.groups(Self.condition, s) != nil { return .reply("conditional", "Сейчас ничего не меняю. Если нужно выполнить действие сразу, дай прямую команду.") }
        if let g = Self.groups(Self.explain, s), aliases[Self.key(g[1])] != nil {
            return .reply("help", "Чтобы показать приложение, скажи «открой \(g[1])», чтобы убрать с экрана, скажи «спрячь \(g[1])».")
        }
        if let g = Self.groups(Self.qualifiedTime, s), aliases[Self.key(g[1])] != nil {
            return .reply("time", "Я не буду менять окно по таймеру. Если действие нужно прямо сейчас без таймера, повтори команду без указания времени.")
        }
        if Self.groups(Self.scopeContrast, s) != nil {
            return .reply("scope", "Приложение не закрываю. Уточни, какое именно окно или вкладку ты имеешь в виду.")
        }
        if let g = Self.groups(Self.ambiguous, s), aliases[Self.key(g[1])] != nil || aliases[Self.key(g[2])] != nil {
            return .reply("choice", "Какое приложение выбрать? Повтори команду с одним названием.")
        }
        if Self.groups(Self.direct, s) != nil, Self.groups(Self.trailingNegative, s) != nil {
            return .reply("negated", "Здесь есть действие и запрет. Ничего не меняю. Скажи отдельно, что нужно сделать.")
        }
        if let g = Self.groups(Self.splitSequence, s) {
            let pair = [clause(g[1], includingCanonical: true), clause(g[2], includingCanonical: true)]
            if case .none = pair[0], case .none = pair[1] { return nil } // other command domains keep existing planner
            if case let .app(v1, a1)? = pair[0], case let .app(v2, a2)? = pair[1] {
                guard clause(g[1], includingCanonical: false) != nil || clause(g[2], includingCanonical: false) != nil else { return nil }
                return .apps([(v1, a1), (v2, a2)])
            }
            // Only intercept when the new grammar owns a clause. Existing supported cross-domain sequences stay intact.
            if clause(g[1], includingCanonical: false) != nil || clause(g[2], includingCanonical: false) != nil {
                return .reply("sequence", "Не разобрал оба шага. Ни один не выполнен; назови действие и приложение для каждого.")
            }
            return nil
        }
        switch clause(s, includingCanonical: false) {
        case let .app(verb, app)?: return .apps([(verb, app)])
        case let .reply(kind, text)?: return .reply(kind, text)
        case nil: return nil
        }
    }
}

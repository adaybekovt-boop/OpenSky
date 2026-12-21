import Foundation

/// Name → entry index over table rows; supports multi-word names (longest span first).
struct NameIndex<Value: Sendable>: Sendable {
    private(set) var exact: [String: Value] = [:]
    private(set) var byStem: [String: Value] = [:]
    private(set) var byCase: [String: Value] = [:]
    private(set) var maxWords = 1
    /// «гит хаб» ≡ «гитхаб»: names with the spaces taken out, and their case-stemmed forms.
    private(set) var glued: [String: Value] = [:]
    private(set) var gluedCase: [String: Value] = [:]

    mutating func add(_ name: String, _ value: Value) {
        let toks = RuMorph.tokenize(name)
        guard !toks.isEmpty else { return }
        maxWords = max(maxWords, toks.count)
        let norm = toks.map(\.norm).joined(separator: " ")
        if exact[norm] == nil { exact[norm] = value }
        if toks.count == 1, toks[0].norm.count >= 5 {
            let st = toks[0].stem
            if byStem[st] == nil { byStem[st] = value }
        }
        if toks.count == 1, toks[0].norm.count >= 4 {
            let cs = RuMorph.caseStem(toks[0].norm)
            if byCase[cs] == nil { byCase[cs] = value }
        }
        let joined = toks.map(\.norm).joined()
        if joined.count >= 5 {
            if glued[joined] == nil { glued[joined] = value }
            let gc = RuMorph.caseStem(joined)
            if gluedCase[gc] == nil { gluedCase[gc] = value }
        }
        if toks.count >= 2, let last = toks.last, last.norm.count >= 4 {
            let key = (toks.dropLast().map(\.norm) + [RuMorph.caseStem(last.norm)]).joined(separator: " ")
            if byCase[key] == nil { byCase[key] = value }
        }
    }

    func lookup(_ toks: ArraySlice<Token>) -> (Value, Double)? {
        let norm = toks.map(\.norm).joined(separator: " ")
        if let v = exact[norm] { return (v, 1.0) }
        if toks.count == 1, let t = toks.first, t.norm.count >= 5, let v = byStem[t.stem] { return (v, 0.95) }
        if toks.count == 1, let t = toks.first, t.norm.count >= 4, let v = byCase[RuMorph.caseStem(t.norm)] { return (v, 0.93) }
        if toks.count >= 2, let last = toks.last, last.norm.count >= 4 {
            let key = (toks.dropLast().map(\.norm) + [RuMorph.caseStem(last.norm)]).joined(separator: " ")
            if let v = byCase[key] { return (v, 0.93) }
        }
        let joined = toks.map(\.norm).joined()
        if joined.count >= 5 {
            if let v = glued[joined] { return (v, 0.96) }
            if let v = gluedCase[RuMorph.caseStem(joined)] { return (v, 0.92) }
        }
        return nil
    }
}

/// Everything slot parsing needs besides the utterance: installed apps and the shared tables.
public struct SlotResolver: Sendable {
    let catalog: AppCatalog
    let tables: LibraryTables
    let indexes: TableIndexes

    init(catalog: AppCatalog, tables: LibraryTables, indexes: TableIndexes) {
        self.catalog = catalog
        self.tables = tables
        self.indexes = indexes
    }

    func candidates(spec: SlotSpec, utterance: Utterance, at start: Int) -> [SlotCandidate] {
        let toks = utterance.tokens
        guard start < toks.count else { return [] }
        let remaining = toks.count - start
        switch spec.type {
        case "app":
            return appCandidates(spec: spec, toks: toks, start: start)
        case "browser":
            return browserCandidates(toks: toks, start: start)
        case "webbrowser":
            return browserCandidates(toks: toks, start: start, kind: "webbrowser")
        case "person":
            let t = toks[start]
            guard Self.looksLikeRecipient(t) else { return [] }
            return [SlotCandidate(length: 1, binding: SlotBinding(value: t.raw, display: t.raw, confidence: 0.9))]
        case "apps":
            return appsCandidates(spec: spec, utterance: utterance, toks: toks, start: start)
        case "site":
            return siteCandidates(spec: spec, toks: toks, start: start)
        case "url":
            return urlCandidates(toks: toks, start: start)
        case "query", "text":
            if spec.noDeictic == true, Self.deicticStarts.contains(toks[start].norm) { return [] }
            // Greedy tail first; shorter spans let literals after the slot match.
            var out: [SlotCandidate] = []
            for len in stride(from: remaining, through: 1, by: -1) {
                var raw = utterance.rawSpan(start, start + len).trimmingCharacters(in: CharacterSet(charactersIn: " «»\"“”'"))
                if raw.isEmpty { continue }
                if spec.type == "query" { raw = SlotResolver.cleanQuery(raw) }
                if raw.isEmpty { continue }
                // «напомни мне через 10 минут»: a bare pronoun is not the thing to remind about.
                if RuMorph.tokenize(raw).allSatisfy({ SlotResolver.emptyWords.contains($0.norm) }) { continue }
                out.append(SlotCandidate(length: len, binding: SlotBinding(value: raw, display: raw, confidence: 0.95 - 0.005 * Double(remaining - len))))
            }
            return out
        case "word":
            let t = toks[start]
            return [SlotCandidate(length: 1, binding: SlotBinding(value: t.raw, display: t.raw, confidence: 0.9))]
        case "expr":
            var out: [SlotCandidate] = []
            for len in stride(from: remaining, through: 1, by: -1) {
                let raw = utterance.rawSpan(start, start + len)
                if MathEval.evaluate(raw) != nil {
                    out.append(SlotCandidate(length: len, binding: SlotBinding(value: raw, display: raw, confidence: 0.95)))
                }
            }
            return out
        case "number", "percent":
            guard let (v, used) = NumberWords.parse(toks[start...]) else { return [] }
            let lo = spec.min ?? 0
            let hi = spec.max ?? (spec.type == "percent" ? 100 : 1_000_000)
            guard v >= lo, v <= hi else { return [] }
            return [SlotCandidate(length: used, binding: SlotBinding(value: String(v), display: String(v), confidence: 1.0))]
        case "duration":
            return Self.durationCandidates(toks: toks, start: start)
        case "enum":
            return enumCandidates(spec: spec, toks: toks, start: start)
        case "folder":
            return nameCandidates(indexes.folders, toks: toks, start: start) { f in
                SlotBinding(value: f.id, display: f.display, extras: ["path": f.path])
            }
        case "city":
            return nameCandidates(indexes.cities, toks: toks, start: start) { c in
                SlotBinding(value: c.tz, display: c.display, extras: ["tz": c.tz])
            }
        case "unit":
            return nameCandidates(indexes.units, toks: toks, start: start) { u in
                SlotBinding(value: u.id, display: u.id, extras: ["kind": u.kind])
            }
        case "lang":
            return nameCandidates(indexes.languages, toks: toks, start: start) { l in
                SlotBinding(value: l.code, display: l.display)
            }
        case "pane":
            return nameCandidates(indexes.panes, toks: toks, start: start) { p in
                SlotBinding(value: p.id, display: p.display, extras: ["url": p.url])
            }
        case "key":
            return keyCandidates(toks: toks, start: start)
        default:
            return []
        }
    }

    // MARK: query cleanup

    static func cleanQuery(_ raw: String) -> String {
        var q = raw.trimmingCharacters(in: CharacterSet(charactersIn: " «»\"“”'?.!"))
        let fillers = ["ролик про ", "ролики про ", "видео про ", "видос про ", "ролик о ", "видео о ", "статью про ", "статью о ",
                       "информацию про ", "информацию о ", "про ", "о "]
        let lower = q.lowercased()
        for f in fillers where lower.hasPrefix(f) {
            q = String(q.dropFirst(f.count))
            break
        }
        return q.trimmingCharacters(in: .whitespaces)
    }

    // MARK: apps

    /// Words that point at something instead of being the thing: «скопируй это», «запиши туда», «выделенный текст».
    static let deicticStarts: Set<String> = [
        "это", "этот", "эта", "эти", "эту", "этого", "его", "её", "ее", "ему", "им", "их", "туда", "сюда", "там", "тут",
        "выделенный", "выделенное", "выделенную", "выделенного", "выбранный", "выбранное", "текущий", "текущее", "текущую",
    ]

    /// Not a person: things people write, send or make («напиши скрипт», «отправь отчёт», «пошли запрос»).
    static let nonRecipients: Set<String> = [
        "скрипт", "код", "текст", "статью", "песню", "книгу", "историю", "программу", "функцию", "идею", "заметку", "заметки", "письмо",
        "сообщение", "смс", "файл", "отчёт", "отчет", "документ", "черновик", "запрос", "тестовый", "тестовое", "новое", "новый",
        "короткое", "длинное", "быстро", "сейчас", "потом", "завтра", "сегодня", "вчера", "пожалуйста", "стих", "рассказ", "сказку",
        "задачу", "команду", "ответ", "список", "резюме", "отзыв", "комментарий", "пост", "твит", "поздравление", "приглашение",
        "скриншот", "скрин", "фото", "картинку", "ссылку", "привет", "всем", "никому", "тест", "message", "text", "code", "script",
        "email", "mail", "file", "report", "document", "draft", "request", "this", "that", "it", "him", "her", "them", "everyone",
    ]

    /// A word that can be the addressee of a message: a name in the dative («Диме», «Марии», «Алексею», «клиенту»), or a Latin name.
    static func looksLikeRecipient(_ t: Token) -> Bool {
        let n = t.norm
        guard n.count >= 2, !nonRecipients.contains(n), !emptyWords.contains(n) else { return false }
        func cyr(_ c: Character) -> Bool { c.unicodeScalars.allSatisfy { (0x0400...0x04FF).contains($0.value) } }
        if n.allSatisfy({ $0.isASCII }) { return n.allSatisfy(\.isLetter) }
        guard n.allSatisfy(cyr) else { return false }
        return ["у", "ю", "е", "и", "ам", "ям", "ой", "ей", "ому", "ему"].contains { n.hasSuffix($0) }
    }

    static let emptyWords: Set<String> = ["мне", "меня", "мной", "его", "её", "ее", "их", "это", "этот", "эту", "этого", "там", "тут", "здесь", "себе", "нам", "обмена", "буфер", "буфера", "clipboard", "us", "me", "it", "this", "that", "there", "here"]

    private func appCandidates(spec: SlotSpec, toks: [Token], start: Int) -> [SlotCandidate] {
        var out: [SlotCandidate] = []
        let maxLen = min(4, toks.count - start)
        guard maxLen >= 1 else { return [] }
        for len in stride(from: maxLen, through: 1, by: -1) {
            let phrase = toks[start..<(start + len)].map(\.raw).joined(separator: " ")
            // «в Заметках»: the case ending of the last word is not part of the app's name.
            var found = catalog.bestMatch(for: phrase, threshold: 0.8)
            if (found?.score ?? 0) < 0.90, let last = toks[start + len - 1] as Token?, last.norm.count >= 5 {
                let stemmed = (toks[start..<(start + len - 1)].map(\.raw) + [RuMorph.caseStem(last.norm)]).joined(separator: " ")
                if let exact = catalog.bestMatch(for: stemmed, threshold: 0.86), exact.score > (found?.score ?? 0),
                   found == nil || found?.app.bundleID == exact.app.bundleID { found = exact }
            }
            guard let m = found else { continue }
            if spec.kind == "chromium", !m.app.isChromium { continue }
            if spec.kind == "tabbrowser", !m.app.isTabScriptable { continue }
            if spec.kind == "webbrowser", !m.app.isWebBrowser { continue }
            out.append(SlotCandidate(length: len, binding: SlotBinding(
                value: m.app.bundleID, display: m.app.displayName, confidence: m.score,
                extras: ["name": m.app.englishName, "path": m.app.appURL.path]
            )))
        }
        return out
    }

    /// «в сафари» and «в браузере» for the tab commands: a Chromium browser or Safari (both have a tab backend).
    private func browserCandidates(toks: [Token], start: Int, kind: String = "tabbrowser") -> [SlotCandidate] {
        var out = appCandidates(spec: SlotSpec(type: "app", kind: kind), toks: toks, start: start)
        let word = toks[start].norm
        if ["браузер", "браузере", "браузера", "браузеру", "browser", "броузер", "броузере"].contains(word) {
            out.append(SlotCandidate(length: 1, binding: SlotBinding(value: "auto", display: "браузер", confidence: 0.9)))
        }
        return out
    }

    private func appsCandidates(spec: SlotSpec, utterance: Utterance, toks: [Token], start: Int) -> [SlotCandidate] {
        let ns = utterance.text as NSString
        func commaBefore(_ i: Int) -> Bool {
            guard i > 0, i < utterance.words.count else { return false }
            let a = utterance.words[i - 1].end, b = utterance.words[i].start
            return b > a && ns.substring(with: NSRange(location: a, length: b - a)).contains(",")
        }
        var ids: [String] = []
        var names: [String] = []
        var pos = start
        var minConf = 1.0
        var results: [SlotCandidate] = []
        let separators: Set<String> = ["и", "и ещё", "плюс", "а также", "with", "and"]
        while pos < toks.count {
            let one = appCandidates(spec: spec, toks: toks, start: pos)
            guard let best = one.first(where: { !ids.contains($0.binding.value) }) else { break }
            ids.append(best.binding.value)
            names.append(best.binding.display)
            minConf = min(minConf, best.binding.confidence)
            pos += best.length
            results.append(SlotCandidate(length: pos - start, binding: SlotBinding(
                value: ids.joined(separator: ","), display: names.joined(separator: ", "), confidence: minConf
            )))
            if pos < toks.count, separators.contains(toks[pos].norm) { pos += 1 }
            else if pos < toks.count, commaBefore(pos) { continue }     // «сафари, календарь, заметки»
            else { break }
        }
        return results.reversed()
    }

    // MARK: sites & urls

    private func siteCandidates(spec: SlotSpec, toks: [Token], start: Int) -> [SlotCandidate] {
        var out: [SlotCandidate] = []
        let maxLen = min(indexes.sites.maxWords, toks.count - start)
        if maxLen >= 1 {
            for len in stride(from: maxLen, through: 1, by: -1) {
                if let (site, q) = indexes.sites.lookup(toks[start..<(start + len)]) {
                    if spec.kind == "search", site.search == nil { continue }
                    out.append(SlotCandidate(length: len, binding: siteBinding(site, confidence: q)))
                }
            }
        }
        if spec.kind != "search", let d = domainBinding(toks[start]) {
            out.append(SlotCandidate(length: 1, binding: d))
        }
        // "сайт X" / "сайте X" prefix
        if ["сайт", "сайте", "сайта", "site"].contains(toks[start].norm), start + 1 < toks.count {
            let inner = siteCandidates(spec: spec, toks: toks, start: start + 1)
            out.append(contentsOf: inner.map { SlotCandidate(length: $0.length + 1, binding: $0.binding) })
        }
        return out
    }

    private func siteBinding(_ site: SiteDef, confidence: Double) -> SlotBinding {
        SlotBinding(value: site.id, display: site.title, confidence: confidence,
                    extras: ["home": site.home, "search": site.search ?? ""])
    }

    private func domainBinding(_ t: Token) -> SlotBinding? {
        let s = t.raw.lowercased()
        if s.hasPrefix("http://") || s.hasPrefix("https://") {
            return SlotBinding(value: t.raw, display: t.raw, confidence: 1.0, extras: ["home": t.raw, "search": ""])
        }
        guard s.contains("."), !s.hasPrefix("."), !s.hasSuffix(".") else { return nil }
        let host = s.split(separator: "/").first.map(String.init) ?? s
        let parts = host.split(separator: ".")
        guard parts.count >= 2, let tld = parts.last, tld.count >= 2, tld.count <= 10, tld.allSatisfy({ $0.isLetter && $0.isASCII }) else { return nil }
        guard parts.allSatisfy({ $0.allSatisfy { $0.isLetter || $0.isNumber || $0 == "-" } }) else { return nil }
        return SlotBinding(value: host, display: host, confidence: 0.98, extras: ["home": "https://\(t.raw)", "search": ""])
    }

    private func urlCandidates(toks: [Token], start: Int) -> [SlotCandidate] {
        var out: [SlotCandidate] = []
        if let d = domainBinding(toks[start]) {
            out.append(SlotCandidate(length: 1, binding: SlotBinding(value: d.extras["home"] ?? d.value, display: d.display, confidence: d.confidence)))
        }
        let maxLen = min(indexes.sites.maxWords, toks.count - start)
        if maxLen >= 1 {
            for len in stride(from: maxLen, through: 1, by: -1) {
                if let (site, q) = indexes.sites.lookup(toks[start..<(start + len)]) {
                    // A bare site name is a weaker url than a real address: the `site` slot owns names.
                    out.append(SlotCandidate(length: len, binding: SlotBinding(value: site.home, display: site.title, confidence: q * 0.9)))
                }
            }
        }
        return out
    }

    // MARK: durations, enums, tables

    static func durationCandidates(toks: [Token], start: Int) -> [SlotCandidate] {
        let unitSeconds: [String: Int] = [
            "секунда": 1, "секунду": 1, "секунды": 1, "секунд": 1, "сек": 1, "second": 1, "seconds": 1, "sec": 1,
            "минута": 60, "минуту": 60, "минуты": 60, "минут": 60, "мин": 60, "minute": 60, "minutes": 60, "min": 60,
            "час": 3600, "часа": 3600, "часов": 3600, "ч": 3600, "hour": 3600, "hours": 3600,
        ]
        var total = 0
        var pos = start
        var any = false
        var results: [SlotCandidate] = []
        while pos < toks.count {
            let w = toks[pos].norm
            if w == "полчаса" { total += 1800; pos += 1; any = true }
            else if w == "полторы" || w == "полтора", pos + 1 < toks.count, let u = unitSeconds[toks[pos + 1].norm] { total += u + u / 2; pos += 2; any = true }
            else if let (n, used) = NumberWords.parse(toks[pos...]), n <= 10_000_000, pos + used < toks.count, let u = unitSeconds[toks[pos + used].norm] {
                total += n * u
                pos += used + 1
                any = true
            } else if let u = unitSeconds[w], u >= 60 { // bare "час" / "минуту"
                total += u
                pos += 1
                any = true
            } else { break }
            results.append(SlotCandidate(length: pos - start, binding: SlotBinding(value: String(total), display: Self.formatDuration(total), confidence: 1.0)))
            if pos < toks.count, toks[pos].norm == "и" { pos += 1 }
        }
        _ = any
        return results.reversed()
    }

    static func formatDuration(_ seconds: Int) -> String {
        let h = seconds / 3600
        let m = (seconds % 3600) / 60
        let s = seconds % 60
        var parts: [String] = []
        if h > 0 { parts.append("\(h) ч") }
        if m > 0 { parts.append("\(m) мин") }
        if s > 0 || parts.isEmpty { parts.append("\(s) с") }
        return parts.joined(separator: " ")
    }

    private func enumCandidates(spec: SlotSpec, toks: [Token], start: Int) -> [SlotCandidate] {
        guard let values = spec.values else { return [] }
        let index = indexes.enumIndex(for: values)
        var out: [SlotCandidate] = []
        let maxLen = min(index.maxWords, toks.count - start)
        guard maxLen >= 1 else { return [] }
        for len in stride(from: maxLen, through: 1, by: -1) {
            if let (v, q) = index.lookup(toks[start..<(start + len)]) {
                out.append(SlotCandidate(length: len, binding: SlotBinding(value: v, display: v, confidence: q)))
            }
        }
        return out
    }

    private func nameCandidates<V: Sendable>(_ index: NameIndex<V>, toks: [Token], start: Int, make: (V) -> SlotBinding) -> [SlotCandidate] {
        var out: [SlotCandidate] = []
        let maxLen = min(index.maxWords, toks.count - start)
        guard maxLen >= 1 else { return [] }
        for len in stride(from: maxLen, through: 1, by: -1) {
            if let (v, q) = index.lookup(toks[start..<(start + len)]) {
                var b = make(v)
                b.confidence = q
                out.append(SlotCandidate(length: len, binding: b))
            }
        }
        return out
    }

    // MARK: key combos

    private func keyCandidates(toks: [Token], start: Int) -> [SlotCandidate] {
        var out: [SlotCandidate] = []
        let maxLen = min(8, toks.count - start)
        guard maxLen >= 1 else { return [] }
        for len in stride(from: maxLen, through: 1, by: -1) {
            if let combo = parseCombo(Array(toks[start..<(start + len)])) {
                out.append(SlotCandidate(length: len, binding: SlotBinding(value: combo, display: Self.prettyCombo(combo), confidence: 0.97)))
            }
        }
        return out
    }

    func parseCombo(_ span: [Token]) -> String? {
        // Expand tokens like "cmd+shift+4" into parts.
        var parts: [Token] = []
        for t in span {
            if t.raw.count > 1, t.raw.contains("+") || (t.raw.contains("-") && t.raw.first != "-") {
                for piece in t.raw.split(whereSeparator: { $0 == "+" || $0 == "-" }) where !piece.isEmpty { parts.append(Token(raw: String(piece))) }
            } else if t.norm == "плюс" || t.norm == "+" || t.norm == "и" {
                continue
            } else {
                parts.append(t)
            }
        }
        guard !parts.isEmpty else { return nil }
        var mods = Set<String>()
        var idx = 0
        var keyName: String?
        while idx < parts.count {
            var matched = false
            // multi-word names first (e.g. "стрелка вниз", "page up")
            for len in stride(from: min(3, parts.count - idx), through: 1, by: -1) {
                let slice = parts[idx..<(idx + len)]
                if let m = indexes.modifiers.lookup(slice)?.0 {
                    mods.insert(m); idx += len; matched = true; break
                }
                if idx + len == parts.count, let k = indexes.keys.lookup(slice)?.0 {
                    keyName = k; idx += len; matched = true; break
                }
            }
            if !matched { return nil }
        }
        guard let key = keyName else { return nil }
        let order = ["ctrl", "option", "shift", "cmd"]
        let prefix = order.filter { mods.contains($0) }
        return (prefix + [key]).joined(separator: "+")
    }

    static func prettyCombo(_ combo: String) -> String {
        combo.split(separator: "+").map { part -> String in
            switch part {
            case "cmd": return "⌘"
            case "shift": return "⇧"
            case "option": return "⌥"
            case "ctrl": return "⌃"
            case "return": return "↩"
            case "escape": return "⎋"
            case "tab": return "⇥"
            case "space": return "␣"
            case "delete": return "⌫"
            case "up": return "↑"
            case "down": return "↓"
            case "left": return "←"
            case "right": return "→"
            default: return part.uppercased()
            }
        }.joined()
    }
}

/// Precomputed lookup structures over `LibraryTables`.
public struct TableIndexes: Sendable {
    var sites = NameIndex<SiteDef>()
    var folders = NameIndex<FolderDef>()
    var cities = NameIndex<CityDef>()
    var units = NameIndex<UnitDef>()
    var languages = NameIndex<LangDef>()
    var panes = NameIndex<PaneDef>()
    var modifiers = NameIndex<String>()
    var keys = NameIndex<String>()
    private var enums: [String: NameIndex<String>] = [:]

    init(tables: LibraryTables, commands: [CommandDef]) {
        for s in tables.sites { for n in s.names + [s.title] { sites.add(n, s) } }
        for f in tables.folders { for n in f.names { folders.add(n, f) } }
        for c in tables.cities { for n in c.names { cities.add(n, c) } }
        for u in tables.units { for n in u.names { units.add(n, u) } }
        for l in tables.languages { for n in l.names { languages.add(n, l) } }
        for p in tables.panes { for n in p.names { panes.add(n, p) } }
        for (canon, names) in tables.modifiers { for n in names { modifiers.add(n, canon) } }
        for k in tables.keys { for n in k.names { keys.add(n, k.key) } }
        for cmd in commands {
            for (_, spec) in cmd.slots ?? [:] where spec.type == "enum" {
                if let v = spec.values { enums[Self.enumKey(v)] = Self.buildEnum(v) }
            }
        }
    }

    private static func enumKey(_ values: [String: [String]]) -> String {
        values.keys.sorted().map { k in k + ":" + (values[k] ?? []).joined(separator: ",") }.joined(separator: ";")
    }

    private static func buildEnum(_ values: [String: [String]]) -> NameIndex<String> {
        var idx = NameIndex<String>()
        for (canon, names) in values {
            idx.add(canon, canon)
            for n in names { idx.add(n, canon) }
        }
        return idx
    }

    func enumIndex(for values: [String: [String]]) -> NameIndex<String> {
        enums[Self.enumKey(values)] ?? Self.buildEnum(values)
    }
}

import Foundation

public struct LibraryMatch: Sendable {
    public let command: CommandDef
    public let bindings: [String: SlotBinding]
    public let score: Double
    public let literalCount: Int
    public let pattern: String
    public let runnerUps: [String]
}

public struct CombinationReport: Sendable {
    public let commandCount: Int
    public let phraseCount: Int
    public let surfaceForms: Int
    /// Finite combinations: spoken variants × values of finite slots (apps, sites, numbers, folders, keys, …).
    public let finiteCombinations: Int
    /// Same count with every slot capped at what people really say (numbers ≤ 100, 5 key modifier sets, pairs of apps unordered, …).
    public let conservativeCombinations: Int
    public let openEndedCommands: Int
    public let byCategory: [String: Int]
}

/// Data-driven command library: phrases + slots + step plans loaded from Commands/*.json.
public final class CommandLibrary: Sendable {
    public let commands: [CommandDef]
    public let tables: LibraryTables
    public let issues: [String]
    public let sourceDescription: String

    let patterns: [CompiledPattern]
    private let firstIndex: [String: [Int]]
    /// Patterns with no literal first word, found through a mandatory word elsewhere in them (the rarest one).
    private let anchorIndex: [String: [Int]]
    /// Patterns made only of slots and optional parts: tried every time.
    private let trueWild: [Int]
    private let indexes: TableIndexes
    private let specsByCommand: [[String: SlotSpec]]

    public static let confidentScore = 0.80

    public init(commands rawCommands: [CommandDef], tables rawTables: LibraryTables, knownOps: Set<String>? = nil, sourceDescription: String = "memory", extraIssues: [String] = []) {
        var issues: [String] = extraIssues
        var seenIDs = Set<String>()
        var commands: [CommandDef] = []
        for c in rawCommands {
            if !seenIDs.insert(c.id).inserted {
                issues.append("дубликат id: \(c.id)")
                continue
            }
            commands.append(c)
        }
        let tables = rawTables
        let indexes = TableIndexes(tables: tables, commands: commands)

        var patterns: [CompiledPattern] = []
        var first: [String: [Int]] = [:]
        var wild: [Int] = []
        var specsByCommand: [[String: SlotSpec]] = []

        for (ci, cmd) in commands.enumerated() {
            let specs = cmd.slots ?? [:]
            specsByCommand.append(specs)
            if cmd.phrases.isEmpty { issues.append("\(cmd.id): нет фраз") }
            if cmd.steps.isEmpty { issues.append("\(cmd.id): нет шагов") }
            for step in cmd.steps {
                if let known = knownOps, !known.contains(step.op) { issues.append("\(cmd.id): неизвестная операция «\(step.op)»") }
                for (_, v) in step.args ?? [:] {
                    for ref in Self.templateRefs(v) where specs[ref] == nil && !Self.builtinRefs.contains(ref) && ref != "item" {
                        issues.append("\(cmd.id): в шаге \(step.op) ссылка на неописанный слот {\(ref)}")
                    }
                }
                if let w = step.when, specs[w] == nil { issues.append("\(cmd.id): when → неописанный слот \(w)") }
                if let f = step.foreach, specs[f] == nil { issues.append("\(cmd.id): foreach → неописанный слот \(f)") }
            }
            for phrase in cmd.phrases {
                do {
                    let nodes = try PatternParser.parse(phrase)
                    var declared = Set<String>()
                    Self.collectSlots(nodes, into: &declared)
                    for s in declared where specs[s] == nil { issues.append("\(cmd.id): «\(phrase)» использует неописанный слот {\(s)}") }
                    let lit = nodes.reduce(0) { $0 + $1.literalCount }
                    let keys = Self.firstKeys(nodes)
                    let pattern = CompiledPattern(commandIndex: ci, source: phrase, nodes: nodes, literalCount: lit, firstKeys: keys)
                    let pi = patterns.count
                    patterns.append(pattern)
                    if keys.isEmpty { wild.append(pi) } else { for k in keys { first[k, default: []].append(pi) } }
                } catch {
                    issues.append("\(cmd.id): фраза «\(phrase)»: \(error)")
                }
            }
        }
        // Anchors for patterns that start with a slot or an optional part: index them by their rarest mandatory word.
        var freq: [String: Int] = [:]
        var options: [(Int, [[String]])] = []
        for pi in wild {
            let sets = Self.anchorKeySets(patterns[pi].nodes)
            options.append((pi, sets))
            for set in sets { for k in set { freq[k, default: 0] += 1 } }
        }
        var anchors: [String: [Int]] = [:]
        var pure: [Int] = []
        for (pi, sets) in options {
            guard let best = sets.min(by: { a, b in a.reduce(0) { $0 + (freq[$1] ?? 0) } < b.reduce(0) { $0 + (freq[$1] ?? 0) } }) else { pure.append(pi); continue }
            for k in best { anchors[k, default: []].append(pi) }
        }
        self.anchorIndex = anchors
        self.trueWild = pure
        self.commands = commands
        self.tables = tables
        self.issues = issues
        self.sourceDescription = sourceDescription
        self.patterns = patterns
        self.firstIndex = first
        self.indexes = indexes
        self.specsByCommand = specsByCommand
    }

    static let builtinRefs: Set<String> = ["home", "now"]

    private static func collectSlots(_ nodes: [PNode], into set: inout Set<String>) {
        for n in nodes {
            switch n {
            case .slot(let s): set.insert(s)
            case .alt(let alts): for a in alts { collectSlots(a, into: &set) }
            case .opt(let o): collectSlots(o, into: &set)
            case .word: break
            }
        }
    }

    /// Keys of the first literal word(s). Empty when the pattern may start with a slot or an optional part.
    private static func firstKeys(_ nodes: [PNode]) -> [String] {
        guard let f = nodes.first else { return [] }
        switch f {
        case .word(let t): return Array(Set([t.norm, t.stem]))
        case .alt(let alts):
            var keys = Set<String>()
            for a in alts {
                guard let af = a.first, case .word(let t) = af else { return [] }
                keys.insert(t.norm)
                keys.insert(t.stem)
            }
            return Array(keys)
        default: return []
        }
    }

    /// For each mandatory top-level word or word-only alternation: the keys (norm and stem) any one of which must be in the phrase.
    private static func anchorKeySets(_ nodes: [PNode]) -> [[String]] {
        var out: [[String]] = []
        for n in nodes {
            switch n {
            case .word(let t): out.append(Array(Set([t.norm, t.stem])))
            case .alt(let alts):
                var keys = Set<String>()
                var ok = true
                for a in alts {
                    guard let w = a.compactMap({ node -> Token? in if case .word(let t) = node { return t } else { return nil } }).first else { ok = false; break }
                    keys.insert(w.norm)
                    keys.insert(w.stem)
                }
                if ok, !keys.isEmpty { out.append(Array(keys)) }
            default: break
            }
        }
        return out
    }

    /// Patterns worth trying for these tokens: those that start with one of them, and the slot-first ones anchored on any of them.
    private func candidateSet(_ tokens: [Token], typos: Bool) -> Set<Int> {
        var set = Set<Int>(trueWild)
        guard let t0 = tokens.first else { return set }
        for key in [t0.norm, t0.stem] { if let l = firstIndex[key] { set.formUnion(l) } }
        for t in tokens { for key in [t.norm, t.stem] { if let l = anchorIndex[key] { set.formUnion(l) } } }
        if typos {
            func near(_ keys: Dictionary<String, [Int]>.Keys, _ w: String, into out: inout Set<Int>, _ dict: [String: [Int]]) {
                guard w.count >= 5 else { return }
                for key in keys where key.count >= 5 && abs(key.count - w.count) <= 1 && RuMorph.sameInitial(key.first, w.first) {
                    if FuzzyMatcher.withinOne(key, w), let l = dict[key] { out.formUnion(l) }
                }
            }
            near(firstIndex.keys, t0.norm, into: &set, firstIndex)
            for t in tokens { near(anchorIndex.keys, t.norm, into: &set, anchorIndex) }
        }
        return set
    }

    static func templateRefs(_ template: String) -> [String] {
        var refs: [String] = []
        var i = template.startIndex
        while i < template.endIndex {
            if template[i] == "{", let close = template[i...].firstIndex(of: "}") {
                let inner = String(template[template.index(after: i)..<close])
                let base = inner.split(whereSeparator: { $0 == "." || $0 == ":" }).first.map(String.init) ?? inner
                refs.append(base)
                i = template.index(after: close)
            } else {
                i = template.index(after: i)
            }
        }
        return refs
    }

    // MARK: - Loading

    /// Directories searched, in order: $SKYDRIVE_COMMANDS_DIR, user dir, app bundle Resources/commands, repo `Commands/` (dev).
    public static func defaultDirectories() -> [URL] {
        var dirs: [URL] = []
        if let env = ProcessInfo.processInfo.environment["SKYDRIVE_COMMANDS_DIR"], !env.isEmpty {
            dirs.append(URL(fileURLWithPath: env, isDirectory: true))
        }
        if let res = Bundle.main.resourceURL?.appendingPathComponent("commands", isDirectory: true),
           FileManager.default.fileExists(atPath: res.path) {
            dirs.append(res)
        }
        let repo = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Commands", isDirectory: true)
        if FileManager.default.fileExists(atPath: repo.path) { dirs.append(repo) }
        return dirs
    }

    public static func userDirectory() -> URL {
        SupportDirectory.url
            .appendingPathComponent("SkyDrive", isDirectory: true)
            .appendingPathComponent("commands", isDirectory: true)
    }

    public static func load(directories: [URL]? = nil, includeUser: Bool = true, knownOps: Set<String>? = nil) -> CommandLibrary {
        let dirs = directories ?? defaultDirectories()
        var allCommands: [CommandDef] = []
        var tables = LibraryTables.empty
        var issues: [String] = []
        let decoder = JSONDecoder()
        var searched = dirs
        if includeUser { searched.append(userDirectory()) }
        var usedPrimary = false
        for (i, dir) in searched.enumerated() {
            let isUser = includeUser && i == searched.count - 1
            // Built-in dirs: the first existing one wins (bundle copy and repo copy are the same data).
            if !isUser, usedPrimary { continue }
            guard let files = try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)
                .filter({ $0.pathExtension == "json" }).sorted(by: { $0.lastPathComponent < $1.lastPathComponent }),
                !files.isEmpty else { continue }
            if !isUser { usedPrimary = true }
            for file in files {
                guard let data = try? Data(contentsOf: file) else { continue }
                if file.lastPathComponent == "tables.json" {
                    do {
                        let t = try decoder.decode(LibraryTables.self, from: data)
                        tables.folders += t.folders; tables.cities += t.cities; tables.units += t.units
                        tables.languages += t.languages; tables.panes += t.panes; tables.keys += t.keys; tables.sites += t.sites
                        for (k, v) in t.modifiers { tables.modifiers[k, default: []] += v }
                    } catch { issues.append("\(file.lastPathComponent): \(error)") }
                } else if file.lastPathComponent == "sites.json" {
                    struct SitesFile: Codable { var sites: [SiteDef] }
                    do { tables.sites += try decoder.decode(SitesFile.self, from: data).sites }
                    catch { issues.append("\(file.lastPathComponent): \(error)") }
                } else if file.lastPathComponent.hasPrefix("_") {
                    continue
                } else {
                    do {
                        var f = try decoder.decode(CommandFile.self, from: data)
                        for i in f.commands.indices where f.commands[i].origin == nil { f.commands[i].origin = isUser ? "user" : "curated" }
                        allCommands += f.commands
                    } catch { issues.append("\(file.lastPathComponent): \(error)") }
                }
            }
        }
        // generated/ subfolder in the user dir (Setup output)
        let gen = userDirectory().appendingPathComponent("generated", isDirectory: true)
        if includeUser, let files = try? FileManager.default.contentsOfDirectory(at: gen, includingPropertiesForKeys: nil).filter({ $0.pathExtension == "json" }) {
            for file in files {
                if let data = try? Data(contentsOf: file), var f = try? decoder.decode(CommandFile.self, from: data) {
                    for i in f.commands.indices { f.commands[i].origin = "generated" }
                    allCommands += f.commands
                }
            }
        }
        return CommandLibrary(commands: allCommands, tables: tables, knownOps: knownOps,
                              sourceDescription: dirs.map(\.path).joined(separator: ", "), extraIssues: issues)
    }

    public var phraseCount: Int { patterns.count }

    public func command(id: String) -> CommandDef? { commands.first { $0.id == id } }

    // MARK: - Matching

    private static let leadingFillers: Set<String> = ["ну", "эй", "слушай", "слышь", "давай", "а", "так", "значит", "ладно", "окей", "ок", "скай", "скайдрайв", "скайдайв", "skydrive", "skydive", "пожалуйста", "плиз", "please", "hey", "ну-ка", "а-ну", "блин", "ой"]
    private static let trailingFillers: Set<String> = ["пожалуйста", "плиз", "please", "быстро", "срочно", "ка", "-ка", "теперь", "сейчас", "мне"]

    private static let politeWords: Set<String> = ["пожалуйста", "плиз", "please", "пжлст", "пожалуйсто"]

    /// Words that carry no command and only pad speech: «выруби вообще весь звук», «ну короче включи там тёмную тему».
    private static let chatter: Set<String> = ["вообще", "ваще", "просто", "типа", "типо", "короче", "блин", "прям", "ну", "вот", "значит", "кстати", "там", "тогда"]

    public func match(_ text: String, catalog: AppCatalog) -> LibraryMatch? {
        let first = matchOnce(text, catalog: catalog)
        if let f = first, f.score >= Self.confidentScore { return first }
        // Second chance: the same phrase without the padding words.
        let parts = text.split(whereSeparator: { $0.isWhitespace }).map(String.init)
        let kept = parts.enumerated().filter { i, w in i == 0 || !Self.chatter.contains(RuMorph.normalizeWord(w.trimmingCharacters(in: CharacterSet(charactersIn: ",.!?…")))) }.map(\.element)
        if kept.count != parts.count, kept.count >= 2, let second = matchOnce(kept.joined(separator: " "), catalog: catalog),
           second.score > (first?.score ?? 0) {
            return LibraryMatch(command: second.command, bindings: second.bindings, score: second.score - 0.01, literalCount: second.literalCount,
                                pattern: second.pattern, runnerUps: second.runnerUps)
        }
        return first
    }

    private func matchOnce(_ text: String, catalog: AppCatalog) -> LibraryMatch? {
        var u = Utterance(text)
        // «закрой, пожалуйста, вкладку»: a polite word in the middle is dropped too.
        if u.words.count > 2 {
            let middle = u.words.dropFirst().dropLast().filter { !$0.quoted && Self.politeWords.contains($0.token.norm) }
            if !middle.isEmpty {
                let cleaned = NSMutableString(string: u.text)
                // Edit from the end so all ranges still refer to the same original UTF-16 offsets.
                // Keep punctuation/whitespace inside literal arguments exactly as written.
                for word in middle.reversed() {
                    cleaned.replaceCharacters(in: NSRange(location: word.start, length: word.end - word.start), with: "")
                }
                u = Utterance(cleaned as String)
            }
        }
        var first = 0, last = u.words.count
        while last - first > 1, !u.words[first].quoted, Self.leadingFillers.contains(u.words[first].token.norm) { first += 1 }
        while last - first > 1, !u.words[last - 1].quoted, Self.trailingFillers.contains(u.words[last - 1].token.norm) { last -= 1 }
        if first != 0 || last != u.words.count {
            u = Utterance(u.rawSpan(first, last))
        }
        let tokens = u.tokens
        guard !tokens.isEmpty else { return nil }
        let resolver = SlotResolver(catalog: catalog, tables: tables, indexes: indexes)

        if let tab = namedTab(u, resolver: resolver) { return tab }
        var best = tryPatterns(candidateSet(tokens, typos: false), u: u, resolver: resolver)
        if best == nil {
            // Slow path: a typo in the first word or in a word the pattern hangs on.
            let typoCandidates = candidateSet(tokens, typos: true).subtracting(candidateSet(tokens, typos: false))
            if !typoCandidates.isEmpty { best = tryPatterns(typoCandidates, u: u, resolver: resolver) }
        }
        if best.map({ $0.score < Self.confidentScore }) ?? true, let core = coreMatch(text: u.text, words: u.words, resolver: resolver) {
            if best.map({ core.score > $0.score }) ?? true { best = core }
        }
        return best
    }

    /// A browser is a modifier of the whole tab request. Remove only an explicit, resolved
    /// modifier, then require a complete match, including the object. Never take a substring.
    private func namedTab(_ u: Utterance, resolver: SlotResolver) -> LibraryMatch? {
        let tokens = u.tokens
        guard tokens.count <= 18, tokens.contains(where: { ["вкладку", "вкладка", "вкладке", "таб", "табе", "tab"].contains($0.norm) }) else { return nil }
        var words = tokens
        var browser: SlotBinding?
        for i in tokens.indices where ["в", "во", "in"].contains(tokens[i].norm) && i + 1 < tokens.count && !u.words[i].quoted {
            let candidates = resolver.candidates(spec: SlotSpec(type: "browser"), utterance: u, at: i + 1)
            guard let match = candidates.first(where: { $0.binding.confidence >= 0.86 }) else { continue }
            guard browser == nil else { return nil }
            words.removeSubrange(i...(i + match.length))
            browser = match.binding
        }
        // «открой новую вкладку X» has the same structure as «открой новую вкладку с X».
        if let i = words.firstIndex(where: { ["вкладку", "таб"].contains($0.norm) }), i > 0,
           ["новую", "новый", "одну"].contains(words[i - 1].norm), i + 1 < words.count,
           !["с", "со", "на", "для"].contains(words[i + 1].norm) {
            words.insert(Token(raw: "с"), at: i + 1)
        } else if browser == nil { return nil }
        let phrase = Utterance(words.map(\.raw).joined(separator: " "))
        guard let m = tryPatterns(candidateSet(phrase.tokens, typos: false), u: phrase, resolver: resolver),
              ["br.tab.new_site", "br.tab.new"].contains(m.command.id), m.score >= Self.confidentScore else { return nil }
        var bindings = m.bindings
        bindings["browser"] = browser
        return LibraryMatch(command: m.command, bindings: bindings, score: min(m.score, browser?.confidence ?? 1),
                            literalCount: m.literalCount, pattern: m.pattern, runnerUps: m.runnerUps)
    }

    // MARK: core extraction (people talk around the command)

    /// Words that, if thrown away, could turn the meaning around: «не закрывай», «как закрыть», «why delete».
    private static let unsafeToDrop: Set<String> = [
        "вчера", "позавчера", "завтра", "послезавтра", "утром", "вечером", "ночью", "неделю", "выходные", "выходных",
        "какие", "какая", "кто", "где", "сколько", "случайно", "нажал", "нажала", "сказал", "сказала", "расскажи", "объясни", "вместо",
        "не", "нет", "ни", "нельзя", "никогда", "без", "кроме", "not", "no", "never", "dont", "don't", "without", "cant", "can't", "stop",
        "как", "почему", "зачем", "why", "how", "если", "if", "когда", "when", "ли",
        // another target or a condition: «на айфоне выключи вайфай», «вкладку с отчётом оставь», «только завтра»
        "оставь", "оставить", "трогай", "только", "пока", "сначала", "айфоне", "айфон", "iphone", "айпаде", "ipad", "телефоне", "часах",
        "телевизоре", "колонке", "наушниках", "удалённо", "удаленно",
        // where something goes matters: «терминал открой справа»
        "справа", "слева", "сверху", "снизу",
    ]

    /// A kept span must not end on a word that needs its continuation: «закрой рекламный баннер, а» + «вкладку…».
    private static let danglingEnd: Set<String> = [
        "и", "а", "но", "или", "да", "с", "со", "в", "во", "на", "по", "к", "ко", "у", "о", "об", "от", "до", "из", "за", "для", "про",
        "без", "под", "над", "при", "чтобы", "что", "потом", "затем", "then", "and",
    ]

    /// When the whole phrase matches nothing: look for the command inside it. Clauses first («закрой заметки, я закончил»),
    /// then the same phrase with a few words dropped from the front and the back («ой, отмени последнее действие»).
    /// Every dropped word costs a little confidence, and nothing that could flip the meaning is ever dropped.
    /// True when the words thrown away hide a second command: «открой календарь и создай событие» must not run as just «открой календарь».
    private func droppedSecondCommand(_ words: [Utterance.Located], from: Int, to: Int, checkLeading: Bool) -> Bool {
        // A word that opens a command and looks like a command: «закрой», «покажи», «open»; not «громко», «потише», «пауза».
        func isVerb(_ w: Utterance.Located) -> Bool {
            let n = w.token.norm
            guard n.count >= 5, firstIndex[n] != nil else { return false }
            if n.unicodeScalars.allSatisfy({ $0.isASCII }) { return true }
            return n.hasSuffix("йте") || n.hasSuffix("ите") || n.last.map { "йиь".contains($0) } ?? false
        }
        // An imperative the library does not know («распакуй», «перемести», «раздай»): thrown away, it would run a different command.
        let notCommands: Set<String> = ["смотри", "слушай", "извини", "прости", "давайте", "послушай", "подожди", "знаешь", "представь", "учти", "пойми", "поверь"]
        func unknownImperative(_ w: Utterance.Located) -> Bool {
            let n = w.token.norm
            guard n.count >= 6, !notCommands.contains(n), !Self.leadingFillers.contains(n), !Self.politeWords.contains(n),
                  n.unicodeScalars.allSatisfy({ (0x0400...0x04FF).contains($0.value) }) else { return false }
            return n.hasSuffix("йте") || n.hasSuffix("ите") || n.hasSuffix("й")
        }
        if checkLeading, from > 0, words[0..<from].contains(where: { isVerb($0) || unknownImperative($0) }) { return true }
        guard to < words.count else { return false }
        let tail = Array(words[to...])
        // A command word within the first few words of what was thrown away: «закрой заметки сохрани документ»,
        // «окно влево, а терминал открой справа». «мне надо посмотреть видео» is only an intention, not a second command.
        let intentions: Set<String> = ["надо", "нужно", "хочу", "хочется", "чтобы", "можно", "могу", "хотел", "хотела", "буду", "будем", "пока", "пытаюсь", "собираюсь", "ли"]
        for (j, w) in tail.prefix(4).enumerated() where isVerb(w) || unknownImperative(w) {
            if tail[0..<j].contains(where: { intentions.contains($0.token.norm) }) { continue }
            return true
        }
        for k in 0..<(tail.count - 1) where Self.leadingJoiners.contains(tail[k].token.norm) && isVerb(tail[k + 1]) { return true }
        return false
    }

    private func coreMatch(text: String, words: [Utterance.Located], resolver: SlotResolver) -> LibraryMatch? {
        guard words.count >= 2, words.count <= 24 else { return nil }
        let ns = text as NSString
        func attempt(_ from: Int, _ to: Int, checkLeading: Bool = false, maxPenalty: Double = .infinity) -> LibraryMatch? {
            let kept = to - from
            guard kept >= 1 else { return nil }
            let dropped = words.count - kept
            // Dropped words must be harmless.
            for i in 0..<words.count where i < from || i >= to {
                if Self.unsafeToDrop.contains(words[i].token.norm) { return nil }
            }
            if droppedSecondCommand(words, from: from, to: to, checkLeading: checkLeading) { return nil }
            if to < words.count, Self.danglingEnd.contains(words[to - 1].token.norm) { return nil }
            let sub = ns.substring(with: NSRange(location: words[from].start, length: words[to - 1].end - words[from].start))
            let u = Utterance(sub)
            guard !u.tokens.isEmpty else { return nil }
            guard var m = tryPatterns(candidateSet(u.tokens, typos: false), u: u, resolver: resolver) else { return nil }
            // Discarding a site or a browser turns an incomplete match into a different action.
            if ["br.tab.new", "br.tab.new_site"].contains(m.command.id) { return nil }
            // A one-word core only counts for commands whose pattern is that single word (no slots to guess).
            if kept == 1 && !m.bindings.isEmpty { return nil }
            let penalty = min(0.03 * Double(dropped), maxPenalty)
            m = LibraryMatch(command: m.command, bindings: m.bindings, score: m.score - penalty, literalCount: m.literalCount,
                             pattern: m.pattern, runnerUps: m.runnerUps)
            return m.score >= Self.confidentScore ? m : nil
        }
        var best: LibraryMatch?
        func consider(_ m: LibraryMatch?) { if let m, best.map({ m.score > $0.score }) ?? true { best = m } }

        // 1) clauses split on punctuation
        var boundaries: [Int] = [0]
        for i in 0..<(words.count - 1) {
            let gap = ns.substring(with: NSRange(location: words[i].end, length: max(0, words[i + 1].start - words[i].end)))
            if gap.contains(where: { ",;:—–.!?".contains($0) }) { boundaries.append(i + 1) }
        }
        boundaries.append(words.count)
        if boundaries.count > 2 {
            for k in 0..<(boundaries.count - 1) { consider(attempt(boundaries[k], boundaries[k + 1], checkLeading: true)) }
        }
        if best != nil { return best }

        // 2) drop up to 3 words in front and 4 behind, fewest dropped first
        var combos: [(Int, Int)] = []
        for a in 0...3 { for b in 0...4 where !(a == 0 && b == 0) { combos.append((a, b)) } }
        combos.sort { ($0.0 + $0.1, $0.0) < ($1.0 + $1.1, $1.0) }
        var bestDropped = Int.max
        for (a, b) in combos {
            if a + b > bestDropped { break }
            let from = a, to = words.count - b
            guard to - from >= 2 else { continue }
            if let m = attempt(from, to, checkLeading: true) {
                consider(m)
                bestDropped = min(bestDropped, a + b)
            }
        }
        if best != nil { return best }

        // 3) a long run-up: «глаза устали от белого фона, переключи на тёмное оформление». Start at a word that opens a command
        // (leftmost first); a command word before it, or anything that could flip the meaning, still stops the extraction.
        if words.count > 5 {
            for i in 4..<min(words.count, 12) where firstIndex[words[i].token.norm] != nil || firstIndex[words[i].token.stem] != nil {
                for b in 0...3 {
                    let to = words.count - b
                    guard to - i >= 2 else { continue }
                    consider(attempt(i, to, checkLeading: true, maxPenalty: 0.12))
                }
                if best != nil { break }
            }
        }
        return best
    }

    private func tryPatterns(_ indices: Set<Int>, u: Utterance, resolver: SlotResolver) -> LibraryMatch? {
        struct Hit { let pi: Int; let state: MatchState; let score: Double; let clean: Bool }
        var hits: [Hit] = []
        for pi in indices.sorted() {
            let p = patterns[pi]
            let cmd = commands[p.commandIndex]
            if let need = cmd.needsApp, resolver.catalog.app(bundleID: need) == nil { continue }
            let run = PatternRun(utterance: u, resolver: resolver, specs: specsByCommand[p.commandIndex])
            guard let st = run.run(p.nodes) else { continue }
            let litAvg = st.litCount > 0 ? st.litSum / Double(st.litCount) : 0.85
            var score = 0.55 + 0.45 * litAvg * st.minSlotConfidence
            if st.litCount == 0 { score = min(score, 0.84) }
            hits.append(Hit(pi: pi, state: st, score: score, clean: litAvg >= 0.95))
        }
        guard !hits.isEmpty else { return nil }
        // Total order, so the same phrase always picks the same command:
        // exact words before typo-matched ones, clearly better fit (3% steps) before priority, then pattern length, then score.
        func bucket(_ h: Hit) -> Int { Int(h.score * 33) }
        hits.sort { a, b in
            if a.clean != b.clean { return a.clean }
            if bucket(a) != bucket(b) { return bucket(a) > bucket(b) }
            let ca = commands[patterns[a.pi].commandIndex], cb = commands[patterns[b.pi].commandIndex]
            if (ca.priority ?? 0) != (cb.priority ?? 0) { return (ca.priority ?? 0) > (cb.priority ?? 0) }
            if patterns[a.pi].literalCount != patterns[b.pi].literalCount { return patterns[a.pi].literalCount > patterns[b.pi].literalCount }
            if a.score != b.score { return a.score > b.score }
            return a.pi < b.pi
        }
        let top = hits[0]
        var seen = Set([commands[patterns[top.pi].commandIndex].id])
        var runners: [String] = []
        for h in hits.dropFirst() {
            let id = commands[patterns[h.pi].commandIndex].id
            if seen.insert(id).inserted { runners.append(id) }
        }
        return LibraryMatch(
            command: commands[patterns[top.pi].commandIndex],
            bindings: top.state.bindings,
            score: top.score,
            literalCount: patterns[top.pi].literalCount,
            pattern: patterns[top.pi].source,
            runnerUps: Array(runners.prefix(3))
        )
    }

    // MARK: - Invoking a command by id (the model's way in)

    public enum InvokeResult: Sendable {
        case plan(ExecutionPlan)
        case failure(String)
    }

    /// Builds the plan of command `id` from explicit slot values (strings, as the model sends them).
    /// Each value is resolved by the same slot machinery that serves spoken phrases.
    public func invoke(id: String, args: [String: String], inputText: String, catalog: AppCatalog) -> InvokeResult {
        guard let ci = commands.firstIndex(where: { $0.id == id }) else { return .failure("Нет команды «\(id)»") }
        let cmd = commands[ci]
        if let need = cmd.needsApp, catalog.app(bundleID: need) == nil { return .failure("Приложение для «\(id)» не установлено") }
        let resolver = SlotResolver(catalog: catalog, tables: tables, indexes: indexes)
        var bindings: [String: SlotBinding] = [:]
        for (name, spec) in specsByCommand[ci] {
            guard let raw = args[name]?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else {
                if let d = spec.default { bindings[name] = SlotBinding(value: d) }
                continue
            }
            switch spec.type {
            case "url" where !OpenTargetSafety.isAllowed(raw):
                return .failure("Такую ссылку не открываю: \(raw.prefix(60))")
            case "text", "query", "word", "url", "expr":
                bindings[name] = SlotBinding(value: raw, display: raw, raw: raw)
            case "app" where catalog.app(bundleID: raw) != nil:
                guard let a = catalog.app(bundleID: raw) else { continue }
                bindings[name] = SlotBinding(value: a.bundleID, display: a.displayName, raw: raw)
            default:
                let u = Utterance(raw)
                let full = u.tokens.count
                let best = resolver.candidates(spec: spec, utterance: u, at: 0)
                    .sorted { ($0.length == full ? 1 : 0, $0.binding.confidence) > ($1.length == full ? 1 : 0, $1.binding.confidence) }
                    .first
                guard let best, best.length == full || spec.type == "enum" else {
                    return .failure("Не понял значение «\(raw)» для «\(name)» в команде \(id)")
                }
                bindings[name] = best.binding
            }
        }
        // A slot a step needs and nobody supplied is an error, not an empty string.
        for step in cmd.steps where step.when.map({ bindings[$0] != nil }) ?? true {
            for v in (step.args ?? [:]).values {
                for name in specsByCommand[ci].keys where bindings[name] == nil && (v.contains("{\(name)}") || v.contains("{\(name).")) {
                    return .failure("Не хватает «\(name)» для команды \(id)")
                }
            }
        }
        let m = LibraryMatch(command: cmd, bindings: bindings, score: 1.0, literalCount: 0, pattern: "model", runnerUps: [])
        var plan = self.plan(for: m, inputText: inputText, catalog: catalog)
        plan = ExecutionPlan(inputText: plan.inputText, routeName: plan.routeName, confidence: 1.0, steps: plan.steps,
                             commandID: plan.commandID, say: plan.say, declaredRisk: plan.declaredRisk, source: .model)
        return .plan(plan)
    }

    // MARK: - Plan building

    public func plan(for match: LibraryMatch, inputText: String, catalog: AppCatalog) -> ExecutionPlan {
        let cmd = match.command
        var steps: [PlanStep] = []
        var counter = 0
        for def in cmd.steps {
            if let w = def.when, match.bindings[w] == nil { continue }
            var items: [String?] = [nil]
            if let f = def.foreach, let b = match.bindings[f] {
                items = b.value.split(separator: ",").map { String($0) }
            }
            for (ii, item) in items.enumerated() {
                counter += 1
                var args: [String: String] = [:]
                for (k, v) in def.args ?? [:] { args[k] = Self.expand(v, bindings: match.bindings, item: item) }
                if def.op == "br.tab.new", let browser = match.bindings["browser"] { args["browser"] = browser.value }
                let baseID = def.id ?? "s\(counter)"
                let stepID = items.count > 1 ? "\(baseID)_\(ii)" : baseID
                var after = def.after ?? []
                if items.count == 1 { after = after.map { $0 } }
                let call = OpCall(def.op, args)
                let caption = Self.expand(def.caption ?? cmd.title, bindings: match.bindings, item: item)
                steps.append(PlanStep(
                    id: stepID,
                    action: Self.action(for: call, catalog: catalog),
                    dependsOn: after,
                    description: caption
                ))
            }
        }
        var say: String?
        if let s = cmd.say { say = Self.expand(s, bindings: match.bindings, item: nil) }
        return ExecutionPlan(
            inputText: inputText,
            routeName: cmd.id,
            confidence: match.score,
            steps: steps,
            commandID: cmd.id,
            say: say,
            declaredRisk: Self.riskClass(cmd.risk)
        )
    }

    static func riskClass(_ s: String?) -> RiskClass? {
        switch s {
        case "reversible": return .reversible
        case "confirm", "requires_confirmation": return .requiresConfirmation
        case "forbidden": return .forbidden
        default: return nil
        }
    }

    /// Core ops keep their historical `StepAction` form so Trace/tests stay stable; everything else is `.op`.
    static func action(for call: OpCall, catalog: AppCatalog) -> StepAction {
        switch call.name {
        case "app.open":
            if let id = call.args["app"], let app = catalog.app(bundleID: id) { return .openApp(app) }
        case "app.hide":
            if let id = call.args["app"], let app = catalog.app(bundleID: id) { return .hideApp(app) }
        case "url.open":
            if let raw = call.args["url"], let url = URL(string: raw) {
                let id = call.args["app"] ?? ""
                if id.isEmpty || id == "auto" { return .openURL(url, inApp: nil) }
                if let app = catalog.app(bundleID: id) { return .openURL(url, inApp: app) }
            }
        default: break
        }
        return .op(call)
    }

    // MARK: - Template expansion

    /// `{slot}` value · `{slot.display}` · `{slot.raw}` · `{slot.q}` percent-encoded value ·
    /// `{slot.home}` / `{slot.path}` / any extra · `{site.search:query}` search URL of a site with `{query}` substituted.
    static func expand(_ template: String, bindings: [String: SlotBinding], item: String?) -> String {
        guard template.contains("{") else { return template }
        var out = ""
        var i = template.startIndex
        while i < template.endIndex {
            if template[i] == "{", let close = template[i...].firstIndex(of: "}") {
                let inner = String(template[template.index(after: i)..<close])
                out += resolve(inner, bindings: bindings, item: item)
                i = template.index(after: close)
            } else {
                out.append(template[i])
                i = template.index(after: i)
            }
        }
        return out
    }

    private static func resolve(_ ref: String, bindings: [String: SlotBinding], item: String?) -> String {
        if ref == "item" { return item ?? "" }
        if ref == "home" { return FileManager.default.homeDirectoryForCurrentUser.path }
        if ref == "now" { return String(Int(Date().timeIntervalSince1970)) }
        // site.search:query
        if let colon = ref.firstIndex(of: ":") {
            let left = String(ref[..<colon])
            let qname = String(ref[ref.index(after: colon)...])
            let parts = left.split(separator: ".").map(String.init)
            guard parts.count == 2, let b = bindings[parts[0]], let q = bindings[qname] else { return "" }
            let tpl = b.extras[parts[1]] ?? ""
            return tpl.replacingOccurrences(of: "{q}", with: percentEncode(q.value))
        }
        let parts = ref.split(separator: ".", maxSplits: 1).map(String.init)
        guard let b = bindings[parts[0]] else { return "" }
        if parts.count == 1 { if parts[0] == "item", let item { return item }; return b.value }
        switch parts[1] {
        case "display": return b.display
        case "raw": return b.raw
        case "q": return percentEncode(b.value)
        case "int": return String(Int(b.value) ?? 0)
        default: return b.extras[parts[1]] ?? ""
        }
    }

    static func percentEncode(_ s: String) -> String {
        var allowed = CharacterSet.urlQueryAllowed
        allowed.remove(charactersIn: "&+=#?/:@;,$")
        return s.addingPercentEncoding(withAllowedCharacters: allowed) ?? s
    }

    // MARK: - Combination estimate

    public func combinationReport(catalog: AppCatalog) -> CombinationReport {
        var surface = 0
        var finite = 0
        var conservative = 0
        var open = 0
        var byCat: [String: Int] = [:]
        for p in patterns {
            let cmd = commands[p.commandIndex]
            let forms = Self.surfaceForms(p.nodes)
            surface += forms
            var slotNames = Set<String>()
            Self.collectSlots(p.nodes, into: &slotNames)
            var mult = 1
            var cmult = 1
            var isOpen = false
            for s in slotNames {
                guard let spec = specsByCommand[p.commandIndex][s] else { continue }
                switch slotCardinality(spec, catalog: catalog) {
                case .finite(let n): mult *= max(1, n); cmult *= max(1, conservativeCap(spec, n, catalog: catalog))
                case .open: isOpen = true
                }
            }
            if isOpen { open += 1 }
            let n = forms * mult
            conservative += forms * cmult
            finite += n
            byCat[cmd.category, default: 0] += n
        }
        return CombinationReport(commandCount: commands.count, phraseCount: patterns.count, surfaceForms: surface,
                                 finiteCombinations: finite, conservativeCombinations: conservative, openEndedCommands: open, byCategory: byCat)
    }

    private enum Cardinality { case finite(Int); case open }

    private func conservativeCap(_ spec: SlotSpec, _ n: Int, catalog: AppCatalog) -> Int {
        switch spec.type {
        case "apps": let a = catalog.entries.count; return max(1, a * (a - 1) / 2)
        case "number": return min(n, 100)
        case "percent": return min(n, 21)
        case "duration": return min(n, 120)
        case "key": return 5 * tables.keys.count
        default: return n
        }
    }

    private func slotCardinality(_ spec: SlotSpec, catalog: AppCatalog) -> Cardinality {
        switch spec.type {
        case "app": return .finite(spec.kind == "chromium" ? max(1, catalog.entries.filter(\.isChromium).count) : catalog.entries.count)
        case "browser": return .finite(max(1, catalog.entries.filter(\.isTabScriptable).count) + 1)
        case "apps": return .finite(catalog.entries.count * catalog.entries.count)
        case "site": return .finite(spec.kind == "search" ? tables.sites.filter { $0.search != nil }.count : tables.sites.count)
        case "url": return .open
        case "query", "text", "expr", "word", "person": return .open
        case "number": return .finite((spec.max ?? 1000) - (spec.min ?? 0) + 1)
        case "percent": return .finite((spec.max ?? 100) - (spec.min ?? 0) + 1)
        case "duration": return .finite(60 * 24)
        case "enum": return .finite(spec.values?.count ?? 1)
        case "folder": return .finite(tables.folders.count)
        case "city": return .finite(tables.cities.count)
        case "unit": return .finite(tables.units.count)
        case "lang": return .finite(tables.languages.count)
        case "pane": return .finite(tables.panes.count)
        case "key": return .finite(16 * tables.keys.count)
        default: return .finite(1)
        }
    }

    private static func surfaceForms(_ nodes: [PNode]) -> Int {
        var total = 1
        for n in nodes {
            switch n {
            case .word, .slot: break
            case .alt(let alts): total *= max(1, alts.reduce(0) { $0 + surfaceForms($1) })
            case .opt(let seq): total *= (1 + surfaceForms(seq))
            }
            if total > 1_000_000 { return 1_000_000 }
        }
        return total
    }
}

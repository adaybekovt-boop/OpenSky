import Foundation

/// One line under the input field: what a click or Tab puts into it.
public struct CommandSuggestion: Sendable, Equatable, Identifiable {
    public enum Kind: Sendable, Equatable { case phrase, value }
    /// Text for the field. A phrase that still waits for a value ends with a space.
    public var text: String
    /// What it does, in the user's words: «Открыть приложение», «Громкость».
    public var title: String
    public var kind: Kind
    public var id: String { text + "|" + title }
}

/// Completes what the person types, from the command library, in a fraction of a millisecond: «закр» → «закрой вкладку»,
/// «открой хр» → «открой Chrome». Patterns are `(открой|запусти) [пожалуйста] {app}`: the part before the first value is a phrase,
/// and the value itself comes from `slotValues` (installed apps, ...).
public final class CommandSuggester: Sendable {
    struct Entry: Sendable {
        var text: String            // normalized, no trailing space
        var shown: String           // as written in the pattern
        var slot: String?
        var title: String
        var priority: Int
    }

    private let entries: [Entry]

    public init(commands: [CommandDef]) {
        var seen = Set<String>()
        var out: [Entry] = []
        for c in commands where c.origin != "generated" || c.needsApp != nil {
            for pattern in c.phrases {
                for (words, slot) in Self.expand(pattern) where !words.isEmpty {
                    let shown = words.joined(separator: " ")
                    let key = Self.normalize(shown) + "|" + (slot ?? "")
                    guard seen.insert(key).inserted else { continue }
                    out.append(Entry(text: Self.normalize(shown), shown: shown, slot: slot, title: c.title, priority: c.priority ?? 0))
                }
            }
        }
        entries = out
    }

    public var count: Int { entries.count }

    /// `slotValues`: slot type or name → the values to offer, as they should be written («app» → names of installed apps).
    public func suggest(_ typed: String, slotValues: [String: [String]] = [:], limit: Int = 5) -> [CommandSuggestion] {
        let q = Self.normalize(typed)
        guard q.count >= 2, limit > 0 else { return [] }
        // «запусти » with the space typed: the phrase is finished, the value is next.
        let spaceTyped = typed.last?.isWhitespace == true
        let qs = spaceTyped ? q + " " : q
        var scored: [(score: Int, s: CommandSuggestion)] = []
        var seen = Set<String>()
        func add(_ score: Int, _ text: String, _ title: String, _ kind: CommandSuggestion.Kind) {
            guard Self.normalize(text) != q, seen.insert(Self.normalize(text)).inserted else { return }
            scored.append((score, CommandSuggestion(text: text, title: title, kind: kind)))
        }
        for e in entries {
            let valuePhase = e.slot != nil && qs.hasPrefix(e.text + " ")
            if e.text.hasPrefix(q) && !valuePhase {
                // The phrase being typed: the shorter the rest, the closer it is.
                add(1000 - (e.text.count - q.count) + e.priority, e.shown + (e.slot != nil ? " " : ""), e.title, .phrase)
            } else if valuePhase, let slot = e.slot, let values = slotValues[slot] {
                // The phrase is typed, a value is being typed.
                let partial = String(qs.dropFirst(e.text.count + 1))
                for v in values {
                    let nv = Self.normalize(v)
                    if partial.isEmpty || nv.hasPrefix(partial) {
                        add(900 - nv.count + e.priority, e.shown + " " + v, e.title, .value)
                    } else if nv.split(separator: " ").contains(where: { $0.hasPrefix(partial) }) {
                        add(600 - nv.count + e.priority, e.shown + " " + v, e.title, .value)
                    }
                }
            } else if q.count >= 3, e.text.split(separator: " ").dropFirst().contains(where: { $0.hasPrefix(q) }) {
                // A word inside the phrase: «тему» finds «включи тёмную тему».
                add(300 - e.text.count + e.priority, e.shown + (e.slot != nil ? " " : ""), e.title, .phrase)
            }
        }
        return Array(scored.sorted { $0.score != $1.score ? $0.score > $1.score : $0.s.text.count < $1.s.text.count }.prefix(limit).map(\.s))
    }

    // MARK: pattern expansion

    static func normalize(_ s: String) -> String {
        s.lowercased().replacingOccurrences(of: "ё", with: "е")
            .split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
    }

    private indirect enum Node {
        case word(String)
        case alt([[Node]])
        case opt([Node])
        case slot(String)
    }

    private static func parse(_ chars: [Character], _ p: inout Int, stop: Set<Character>) -> [Node] {
        var out: [Node] = []
        while p < chars.count, !stop.contains(chars[p]) {
            let ch = chars[p]
            switch ch {
            case " ": p += 1
            case "(":
                p += 1
                out.append(.alt(parseAlts(chars, &p, close: ")")))
            case "[":
                p += 1
                out.append(.opt(parseAlts(chars, &p, close: "]").first ?? []))
            case "{":
                p += 1
                var name = ""
                while p < chars.count, chars[p] != "}" { name.append(chars[p]); p += 1 }
                p += 1
                out.append(.slot(name))
            case ")", "]", "}", "|":
                p += 1      // a stray bracket: skipped, the rest of the pattern still reads
            default:
                var w = ""
                while p < chars.count, !" ()[]{}|".contains(chars[p]) { w.append(chars[p]); p += 1 }
                if !w.isEmpty { out.append(.word(w)) }
            }
        }
        return out
    }

    private static func parseAlts(_ chars: [Character], _ p: inout Int, close: Character) -> [[Node]] {
        var alts: [[Node]] = []
        while true {
            alts.append(parse(chars, &p, stop: ["|", close]))
            guard p < chars.count else { break }
            let c = chars[p]
            p += 1
            if c == close { break }
        }
        return alts
    }

    /// Phrases up to the first value: every alternative of the leading group, the first alternative of the later ones, options skipped.
    static func expand(_ pattern: String) -> [(words: [String], slot: String?)] {
        var p = 0
        let nodes = parse(Array(pattern), &p, stop: [])
        var out: [(words: [String], slot: String?)] = []
        func walk(_ rest: ArraySlice<Node>, _ acc: [String], leading: Bool) {
            guard out.count < 40 else { return }
            guard let first = rest.first else { out.append((acc, nil)); return }
            let tail = rest.dropFirst()
            switch first {
            case .word(let w): walk(tail, acc + [w], leading: false)
            case .slot(let name): out.append((acc, name))
            case .opt: walk(tail, acc, leading: leading)
            case .alt(let alts):
                for alt in (leading ? alts : Array(alts.prefix(1))) {
                    walk(ArraySlice(alt) + tail, acc, leading: false)
                }
            }
        }
        walk(ArraySlice(nodes), [], leading: true)
        return out
    }
}

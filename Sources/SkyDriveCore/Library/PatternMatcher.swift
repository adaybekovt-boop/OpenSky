import Foundation

// MARK: - Utterance

/// A tokenized utterance that remembers where each token sits in the original text.
public struct Utterance: Sendable {
    public struct Located: Sendable {
        public let token: Token
        public let start: Int   // UTF-16 offset in `text`
        public let end: Int
        let quoted: Bool
    }
    public let text: String
    public let words: [Located]
    public var tokens: [Token] { words.map(\.token) }

    public init(_ text: String) {
        self.text = text
        let ns = text as NSString
        var out: [Located] = []
        let ws = CharacterSet.whitespacesAndNewlines
        let edge = CharacterSet(charactersIn: ",.!?;:«»\"'“”„()[]{}…—–")
        var offset = 0
        var first: Int?, last = 0, quotedWord = false
        var closingQuote: Unicode.Scalar?
        func emit() {
            if let first {
                let raw = ns.substring(with: NSRange(location: first, length: last - first))
                out.append(Located(token: Token(raw: raw), start: first, end: last, quoted: quotedWord))
            }
            first = nil
            quotedWord = false
        }
        for scalar in text.unicodeScalars {
            let next = offset + (scalar.value > 0xFFFF ? 2 : 1)
            if ws.contains(scalar) {
                emit()
            } else {
                if let close = closingQuote {
                    if scalar == close { closingQuote = nil }
                } else {
                    switch scalar {
                    case "«": closingQuote = "»"
                    case "“": closingQuote = "”"
                    case "\"": closingQuote = "\""
                    default: break
                    }
                }
                if !edge.contains(scalar) {
                    if first == nil { first = offset }
                    last = next
                    if closingQuote != nil { quotedWord = true }
                }
            }
            offset = next
        }
        emit()
        self.words = out
    }

    /// Original text of tokens [from, to) including inner punctuation.
    public func rawSpan(_ from: Int, _ to: Int) -> String {
        guard from < to, from >= 0, to <= words.count else { return "" }
        let ns = text as NSString
        return ns.substring(with: NSRange(location: words[from].start, length: words[to - 1].end - words[from].start))
    }
}

// MARK: - Pattern nodes

indirect enum PNode: Sendable {
    case word(Token)
    case alt([[PNode]])
    case opt([PNode])
    case slot(String)

    var literalCount: Int {
        switch self {
        case .word: return 1
        case .alt(let alts): return alts.map { $0.reduce(0) { $0 + $1.literalCount } }.min() ?? 0
        case .opt: return 0
        case .slot: return 0
        }
    }
}

enum PatternError: Error, CustomStringConvertible {
    case syntax(String)
    var description: String {
        if case .syntax(let m) = self { return m }
        return "syntax"
    }
}

enum PatternParser {
    static func parse(_ source: String) throws -> [PNode] {
        let chars = Array(source)
        var pos = 0
        let nodes = try parseSeq(chars, &pos, stopAt: [])
        if pos < chars.count { throw PatternError.syntax("unexpected '\(chars[pos])' in «\(source)»") }
        return nodes
    }

    private static func parseSeq(_ c: [Character], _ p: inout Int, stopAt: Set<Character>) throws -> [PNode] {
        var out: [PNode] = []
        while p < c.count {
            let ch = c[p]
            if stopAt.contains(ch) { break }
            if ch == " " { p += 1; continue }
            switch ch {
            case "(":
                p += 1
                let alts = try parseAlts(c, &p, close: ")")
                out.append(.alt(alts))
            case "[":
                p += 1
                let alts = try parseAlts(c, &p, close: "]")
                out.append(.opt(alts.count == 1 ? alts[0] : [.alt(alts)]))
            case "{":
                p += 1
                var name = ""
                while p < c.count, c[p] != "}" { name.append(c[p]); p += 1 }
                guard p < c.count else { throw PatternError.syntax("unclosed {") }
                p += 1
                out.append(.slot(name))
            case ")", "]", "}", "|":
                throw PatternError.syntax("unexpected '\(ch)'")
            default:
                var word = ""
                while p < c.count, !" ()[]{}|".contains(c[p]) { word.append(c[p]); p += 1 }
                out.append(.word(Token(raw: word)))
            }
        }
        return out
    }

    private static func parseAlts(_ c: [Character], _ p: inout Int, close: Character) throws -> [[PNode]] {
        var alts: [[PNode]] = []
        while true {
            let seq = try parseSeq(c, &p, stopAt: ["|", close])
            alts.append(seq)
            guard p < c.count else { throw PatternError.syntax("unclosed group") }
            if c[p] == "|" { p += 1; continue }
            if c[p] == close { p += 1; break }
        }
        return alts
    }
}

// MARK: - Slot values

public struct SlotBinding: Sendable, Equatable {
    public var value: String
    public var display: String
    public var raw: String
    public var confidence: Double
    public var extras: [String: String]

    public init(value: String, display: String? = nil, raw: String = "", confidence: Double = 1.0, extras: [String: String] = [:]) {
        self.value = value
        self.display = display ?? value
        self.raw = raw
        self.confidence = confidence
        self.extras = extras
    }
}

struct SlotCandidate: Sendable {
    let length: Int
    let binding: SlotBinding
}

// MARK: - Compiled patterns

struct CompiledPattern: Sendable {
    let commandIndex: Int
    let source: String
    let nodes: [PNode]
    let literalCount: Int
    /// Keys (norm and stem) of the first literal word(s); empty ⇒ wildcard (starts with a slot or optional).
    let firstKeys: [String]
}

struct MatchState: Sendable {
    var bindings: [String: SlotBinding] = [:]
    var litSum: Double = 0
    var litCount: Int = 0
    var minSlotConfidence: Double = 1.0
    var slotSpans: [String: Range<Int>] = [:]
}

/// One matching attempt of one pattern against one utterance. Not shared between threads.
final class PatternRun {
    let utterance: Utterance
    let tokens: [Token]
    let resolver: SlotResolver
    let specs: [String: SlotSpec]
    var budget = 6000
    var memo: [String: [SlotCandidate]] = [:]

    init(utterance: Utterance, resolver: SlotResolver, specs: [String: SlotSpec]) {
        self.utterance = utterance
        self.tokens = utterance.tokens
        self.resolver = resolver
        self.specs = specs
    }

    func run(_ nodes: [PNode]) -> MatchState? {
        step(nodes[...], 0, MatchState()) { ti, st in ti == tokens.count ? st : nil }
    }

    private func candidates(_ name: String, at ti: Int) -> [SlotCandidate] {
        let key = "\(name)@\(ti)"
        if let cached = memo[key] { return cached }
        guard let spec = specs[name] else { memo[key] = []; return [] }
        let c = resolver.candidates(spec: spec, utterance: utterance, at: ti)
        memo[key] = c
        return c
    }

    private func step(_ nodes: ArraySlice<PNode>, _ ti: Int, _ st: MatchState, _ k: (Int, MatchState) -> MatchState?) -> MatchState? {
        budget -= 1
        if budget < 0 { return nil }
        guard let first = nodes.first else { return k(ti, st) }
        let rest = nodes.dropFirst()
        switch first {
        case .word(let w):
            guard ti < tokens.count, let q = RuMorph.literalQuality(pattern: w, input: tokens[ti]) else { return nil }
            var s = st
            s.litSum += q
            s.litCount += 1
            return step(rest, ti + 1, s, k)
        case .alt(let alts):
            for alt in alts {
                if let r = step(alt[...], ti, st, { ti2, s2 in step(rest, ti2, s2, k) }) { return r }
            }
            return nil
        case .opt(let seq):
            if let r = step(seq[...], ti, st, { ti2, s2 in step(rest, ti2, s2, k) }) { return r }
            return step(rest, ti, st, k)
        case .slot(let name):
            for cand in candidates(name, at: ti) {
                var s = st
                var b = cand.binding
                b.raw = utterance.rawSpan(ti, ti + cand.length)
                s.bindings[name] = b
                s.slotSpans[name] = ti..<(ti + cand.length)
                s.minSlotConfidence = min(s.minSlotConfidence, b.confidence)
                if let r = step(rest, ti + cand.length, s, k) { return r }
            }
            return nil
        }
    }
}

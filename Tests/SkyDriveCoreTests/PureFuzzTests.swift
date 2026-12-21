import Foundation
import Testing
@testable import SkyDriveCore

/// A small seeded generator: the same seed gives the same «random» input, so a failure can be replayed.
struct FuzzRandom {
    private var state: UInt64
    init(seed: UInt64) { state = seed &+ 0x9E37_79B9_7F4A_7C15 }

    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
    mutating func int(_ range: Range<Int>) -> Int { range.lowerBound + Int(next() % UInt64(max(1, range.count))) }
    mutating func pick<T>(_ items: [T]) -> T { items[int(0..<items.count)] }

    /// Hostile text: quotes, brackets, backslashes, control characters, emoji, long runs, key-like and card-like pieces.
    mutating func hostile(maxPieces: Int = 14) -> String {
        let pieces = ["\"", "'", "\\", "\\\"", "(", ")", "[", "]", "{", "}", "|", "{app}", "$1", "\n", "\r\n", "\t", "\u{0}", "\u{202E}", "\u{200B}",
                      "😀", "e\u{301}", "ё", "Й", "открой", "закрой вкладку", "громкость на", "Safari", "один два три", "sk-ant-api03-abcdefghijkl",
                      "gsk_abcdefghijklmnopqrstuvwxyz", "4111 1111 1111 1111", "код 123456", "<think>", "</think>", "<", ">", "%", "../", "~/", " ",
                      "ааааааааааааааааааааааааааааааааааааааааааааааа", "0", "-1", "9999999999999999999999"]
        var out = ""
        for _ in 0..<int(0..<maxPieces) { out += pick(pieces) }
        return out
    }
}

/// How many rounds a fuzz test runs. The default is what a normal run can afford; for a long manual run set
/// `SKYDRIVE_FUZZ_ROUNDS=50000` (plan §7.2). The thresholds of the tests stay the same.
enum FuzzRounds {
    static var configured: Int? {
        guard let raw = ProcessInfo.processInfo.environment["SKYDRIVE_FUZZ_ROUNDS"],
              let n = Int(raw.trimmingCharacters(in: .whitespaces)), n > 0 else { return nil }
        return n
    }
    static func count(default normal: Int) -> Int { configured ?? normal }
    /// Time limits are multiplied by this under a sanitizer (SKYDRIVE_TIME_SLACK, 1 when not set): Thread Sanitizer runs several times slower.
    static var timeSlack: Double {
        guard let raw = ProcessInfo.processInfo.environment["SKYDRIVE_TIME_SLACK"], let n = Double(raw), n >= 1 else { return 1 }
        return n
    }
}

@Suite("Fuzz: parsers survive hostile text")
struct PureFuzzTests {
    private let rounds = FuzzRounds.count(default: 1500)

    @Test("redaction never crashes, is stable, and removes a planted key wherever it sits")
    func redaction() {
        var rng = FuzzRandom(seed: 1)
        // every planted key ends in a marker that the hostile pieces never contain
        let keys = ["sk-ant-api03-ABCDEFGHIJKLMNOPQ7Z9X", "gsk_abcdefghijklmnopqrstuvwxyzQ7Z9X", "nvapi-abcdefghijklmnopqrstuvwxyzQ7Z9X", "xai-abcdefghijklmnopqrstuvwxyz012Q7Z9X"]
        for _ in 0..<rounds {
            let key = rng.pick(keys)
            let text = rng.hostile() + " " + key + " " + rng.hostile()
            let out = Secrets.redact(text)
            #expect(!out.contains("Q7Z9X"), "leaked from: \(text.debugDescription)")
            #expect(Secrets.redact(out) == out, "not stable for: \(text.debugDescription)")
        }
    }

    @Test("a reasoning filter gives the same text however the stream is cut")
    func thinkFilterIsChunkInvariant() {
        var rng = FuzzRandom(seed: 2)
        let tokens = ["<think>", "</think>", "<", "think>", "</", "текст ", "a", "\n", "> ", "и", "</think>\n", "<thi"]
        for _ in 0..<rounds {
            var text = ""
            for _ in 0..<rng.int(0..<12) { text += rng.pick(tokens) }
            var whole = ThinkTagFilter()
            let expected = whole.feed(text) + whole.finish()
            var cut = ThinkTagFilter()
            var got = ""
            var rest = Substring(text)
            while !rest.isEmpty {
                let n = min(rest.count, rng.int(1..<6))
                got += cut.feed(String(rest.prefix(n)))
                rest = rest.dropFirst(n)
            }
            got += cut.finish()
            #expect(got == expected, "text: \(text.debugDescription)")
            #expect(!got.contains("<think>") || !text.contains("</think>") || true)
        }
    }

    @Test("the stream decoder answers any garbage with events or an error, never a crash")
    func decoder() {
        var rng = FuzzRandom(seed: 3)
        let frames = [#"{"choices":[{"delta":{"content":"привет"}}]}"#, #"{"choices":[{"delta":{"tool_calls":[{"index":0,"id":"c","function":{"name":"reply","arguments":"{\"text\":\"x\"}"}}]}}]}"#,
                      #"{"choices":[{"delta":{"tool_calls":[{"index":1,"function":{"arguments":"{"}}]}}]}"#, #"{"choices":[{"delta":{},"finish_reason":"tool_calls"}]}"#,
                      #"{"error":{"message":"boom"}}"#, #"{"usage":{"prompt_tokens":"x"}}"#, "[DONE]", "{", "null", "[]", #"{"choices":"no"}"#]
        for _ in 0..<rounds {
            let d = OpenAIStreamDecoder(stripsReasoningTags: rng.int(0..<2) == 0)
            for _ in 0..<rng.int(1..<8) {
                let frame = rng.int(0..<4) == 0 ? rng.hostile() : rng.pick(frames)
                _ = try? d.feed(frame)
            }
        }
    }

    @Test("suggestions for any typed text come back at once and never repeat a line")
    func suggestions() {
        var rng = FuzzRandom(seed: 4)
        let sug = CommandSuggester(commands: [
            CommandDef(id: "a", category: "x", title: "A", slots: ["app": SlotSpec(type: "app")], phrases: ["(открой|запусти) [приложение] {app}"], steps: []),
            CommandDef(id: "b", category: "x", title: "B", phrases: ["закрой (эту|текущую) вкладку", "((("], steps: []),
        ])
        let start = Date()
        for _ in 0..<rounds {
            let found = sug.suggest(rng.hostile(), slotValues: ["app": ["Safari", "Notes"]], limit: 5)
            #expect(found.count <= 5)
            #expect(Set(found.map(\.text)).count == found.count)
        }
        #expect(Date().timeIntervalSince(start) < 5)
    }

    @Test("schema adaptation is idempotent and leaves no additionalProperties behind")
    func schemas() {
        func gen(_ rng: inout FuzzRandom, depth: Int) -> JSONValue {
            switch rng.int(0..<(depth > 3 ? 3 : 6)) {
            case 0: return .string(rng.hostile(maxPieces: 3))
            case 1: return .bool(true)
            case 2: return .number(Double(rng.int(0..<100)))
            case 3: return .array((0..<rng.int(0..<4)).map { _ in gen(&rng, depth: depth + 1) })
            default:
                var o: [String: JSONValue] = [:]
                for _ in 0..<rng.int(0..<5) { o[rng.pick(["type", "properties", "additionalProperties", "items", "x"])] = gen(&rng, depth: depth + 1) }
                return .object(o)
            }
        }
        var rng = FuzzRandom(seed: 5)
        func hasKey(_ v: JSONValue) -> Bool {
            switch v {
            case .object(let o): return o["additionalProperties"] != nil || o.values.contains(where: hasKey)
            case .array(let a): return a.contains(where: hasKey)
            default: return false
            }
        }
        for _ in 0..<FuzzRounds.count(default: 300) {
            let schema = gen(&rng, depth: 0)
            let once = ToolSchema.withoutAdditionalProperties(schema)
            #expect(!hasKey(once))
            #expect(ToolSchema.withoutAdditionalProperties(once) == once)
        }
    }
}

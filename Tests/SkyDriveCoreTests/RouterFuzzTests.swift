import Foundation
import Testing
@testable import SkyDriveCore

private func fuzzCatalog() -> AppCatalog {
    func e(_ id: String, _ en: String, _ ru: String, _ aliases: [String]) -> AppEntry {
        AppEntry(bundleID: id, englishName: en, localizedName: ru, aliases: aliases,
                 appURL: URL(fileURLWithPath: "/Applications/\(en).app"), urlSchemes: [], hasScriptingDictionary: true)
    }
    return AppCatalog(entries: [
        e("com.apple.Safari", "Safari", "Safari", ["Safari", "Сафари"]),
        e("com.apple.Notes", "Notes", "Заметки", ["Notes", "Заметки"]),
        e("ru.keepcoder.Telegram", "Telegram", "Telegram", ["Telegram", "Телеграм", "Телега"]),
        e("com.apple.finder", "Finder", "Finder", ["Finder", "Файндер"]),
    ])
}

/// Undoes AppleScript string escaping; nil when the literal is malformed.
private func unquoteAS(_ literal: String) -> String? {
    guard literal.count >= 2, literal.first == "\"", literal.last == "\"" else { return nil }
    var out = ""
    var chars = Array(literal.dropFirst().dropLast())[...]
    while let c = chars.popFirst() {
        if c == "\\" {
            guard let n = chars.popFirst(), n == "\\" || n == "\"" else { return nil }
            out.append(n)
        } else if c == "\"" {
            return nil          // a bare quote would end the string early: the script could be changed from inside the text
        } else {
            out.append(c)
        }
    }
    return out
}

@Suite("Fuzz: router, quoting, speech cleanup")
struct RouterFuzzTests {
    @Test("text can never leave the AppleScript string it is put into")
    func quotingHolds() {
        var rng = FuzzRandom(seed: 10)
        for _ in 0..<FuzzRounds.count(default: 3000) {
            let s = rng.hostile(maxPieces: 20)
            #expect(unquoteAS(quoteAS(s)) == s, "text: \(s.debugDescription)")
        }
        for s in ["\"", "\\", "\\\"", "\" & (do shell script \"rm -rf ~\") & \"", "\\\\\"", ""] {
            #expect(unquoteAS(quoteAS(s)) == s)
        }
    }

    @Test("any text, even hostile or mutated from real phrases, is answered fast, by known operations only")
    func routerSurvives() {
        let library = CommandLibrary.load(includeUser: false, knownOps: OpRegistry.allKnownOps)
        let router = CommandRouter(catalog: fuzzCatalog(), library: library)
        var rng = FuzzRandom(seed: 11)
        // real phrases from the library, then damaged: a letter lost, doubled, swapped, a hostile piece inserted
        var seeds: [String] = []
        for c in library.commands where c.origin != "generated" {
            for p in c.phrases.prefix(2) {
                for (words, slot) in CommandSuggester.expand(p).prefix(2) {
                    seeds.append(words.joined(separator: " ") + (slot == nil ? "" : " Safari"))
                }
            }
        }
        #expect(seeds.count > 100)
        func mutate(_ s: String) -> String {
            var chars = Array(s)
            guard !chars.isEmpty else { return rng.hostile() }
            switch rng.int(0..<5) {
            case 0: chars.remove(at: rng.int(0..<chars.count))
            case 1: let i = rng.int(0..<chars.count); chars.insert(chars[i], at: i)
            case 2: if chars.count > 1 { let i = rng.int(0..<(chars.count - 1)); chars.swapAt(i, i + 1) }
            case 3: chars.insert(contentsOf: Array(rng.hostile(maxPieces: 3)), at: rng.int(0..<(chars.count + 1)))
            default: return String(chars).uppercased() + rng.hostile(maxPieces: 2)
            }
            return String(chars)
        }
        let known = OpRegistry.allKnownOps
        var times: [Double] = []
        var unknown: [String] = []
        // 500 inputs, not thousands: this is CPU-heavy in a debug build and the timing tests next to it stall when it hogs the machine.
        // SKYDRIVE_FUZZ_ROUNDS raises it for a long manual run; the thresholds below do not change.
        for i in 0..<FuzzRounds.count(default: 500) {
            let input = i % 4 == 0 ? rng.hostile(maxPieces: 18) : mutate(rng.pick(seeds))
            let start = ContinuousClock.now
            let plan = router.route(input)
            let spent = ContinuousClock.now - start
            times.append(Double(spent.components.seconds) * 1000 + Double(spent.components.attoseconds) / 1e15)
            for step in plan?.steps ?? [] {
                if case .op(let c) = step.action, !known.contains(c.name) { unknown.append("\(input.debugDescription) → \(c.name)") }
            }
        }
        #expect(unknown.isEmpty, "unknown operations: \(unknown.prefix(5))")
        // Debug build on a shared machine: «not pathological» is what is checked. 99 of 100 answers are fast; none takes seconds.
        let sorted = times.sorted()
        let p99 = sorted.isEmpty ? 0 : sorted[min(sorted.count - 1, Int(Double(sorted.count) * 0.99))]
        #expect(p99 < 400 * FuzzRounds.timeSlack, "p99 \(p99) ms")
        #expect((sorted.last ?? 0) < 3000 * FuzzRounds.timeSlack, "the slowest answer took \(sorted.last ?? 0) ms")
    }

    @Test("speech cleanup and tokenizing survive hostile text")
    func speechSurvives() {
        var rng = FuzzRandom(seed: 12)
        for _ in 0..<FuzzRounds.count(default: 2000) {
            let s = rng.hostile(maxPieces: 20)
            _ = SpeechTextProcessor.resolveSelfCorrection(s)
            _ = SpeechTextProcessor.isLikelyIncomplete(s)
            _ = SpeechTextProcessor.normalizeASRPhonetics(s)
            _ = RuMorph.tokenize(s)
            _ = PlanMemory.key(for: s)
            _ = YesNo.classify(s)
        }
    }
}

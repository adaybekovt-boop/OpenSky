import Foundation
import Testing
@testable import SkyDriveCore

@Suite("App names as the ear hears them")
struct EntityDictionaryTests {
    private func entry(_ id: String, _ en: String, _ aliases: [String] = []) -> AppEntry {
        AppEntry(bundleID: id, englishName: en, localizedName: en, aliases: aliases,
                 appURL: URL(fileURLWithPath: "/Applications/\(en).app"), urlSchemes: [], hasScriptingDictionary: false)
    }
    private func catalog(_ dict: EntityDictionary) -> AppCatalog {
        AppCatalog(entries: [entry("com.brave.Browser", "Brave Browser", ["Brave"]), entry("com.apple.Safari", "Safari"),
                             entry("com.google.GeminiMacOS", "Gemini"), entry("ru.keepcoder.Telegram", "Telegram"),
                             entry("com.spotify.client", "Spotify")], dictionary: dict)
    }
    private func isolated() -> EntityDictionary {
        let d = UserDefaults(suiteName: "skydrive.tests.entities.\(UUID().uuidString)")!
        return EntityDictionary(defaults: d)
    }

    @Test("misheard names find their app where an app is expected, strict callers and ambiguity stay out")
    func phonetic() {
        let cat = catalog(isolated())
        #expect(EntityDictionary.key("прийв") == EntityDictionary.key("Brave"))
        #expect(cat.bestMatch(for: "прийв")?.app.bundleID == "com.brave.Browser")
        #expect(cat.bestMatch(for: "джемини")?.app.bundleID == "com.google.GeminiMacOS")
        #expect(cat.bestMatch(for: "спотифай")?.app.bundleID == "com.spotify.client")
        #expect(cat.bestMatch(for: "прийв", threshold: 0.9) == nil)
        #expect(cat.bestMatch(for: "напиши маме что я опоздаю") == nil)
        #expect(cat.bestMatch(for: "первую") == nil)       // same consonants as Brave, but a Russian word
        let twins = AppCatalog(entries: [entry("a.brave", "Brave"), entry("a.prov", "Prof")], dictionary: isolated())
        #expect(twins.bestMatch(for: "прийв") == nil)
        let router = CommandRouter(catalog: cat, library: CommandLibrary.load(includeUser: false, knownOps: OpRegistry.allKnownOps))
        guard case .openApp(let a)? = router.route("запусти прийв")?.steps.first?.action else { Issue.record("not opened"); return }
        #expect(a.bundleID == "com.brave.Browser")
    }

    @Test("a failed «открой X» followed by a working open of a like-sounding app is learned; unrelated apps are not")
    func learning() {
        let dict = isolated()
        let cat = catalog(dict)
        func outcome(_ text: String, _ status: TraceStatus, _ app: AppEntry?) -> ExecutionOutcome {
            let s = TraceSession(inputText: text)
            let steps = app.map { [PlanStep(id: "1", action: .openApp($0), description: "open")] } ?? []
            return ExecutionOutcome(trace: s.finish(status: status, summary: nil, error: nil),
                                    plan: ExecutionPlan(inputText: text, routeName: "x", confidence: 1, steps: steps), stepResults: [], snapshot: nil)
        }
        let brave = cat.app(bundleID: "com.brave.Browser")!
        let telegram = cat.app(bundleID: "ru.keepcoder.Telegram")!
        dict.observe(outcome("открой прейвер", .failed, nil), catalog: cat)
        dict.observe(outcome("открой Telegram", .succeeded, telegram), catalog: cat)
        #expect(dict.learnedCount == 0)
        dict.observe(outcome("открой прейвер", .failed, nil), catalog: cat)
        dict.observe(outcome("открой Brave", .succeeded, brave), catalog: cat)
        #expect(dict.learnedBundleID(for: "прейвер") == "com.brave.Browser")
        #expect(cat.bestMatch(for: "прейвер")?.app.bundleID == "com.brave.Browser")
    }
}

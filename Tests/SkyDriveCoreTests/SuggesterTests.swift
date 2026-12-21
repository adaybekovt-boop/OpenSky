import Foundation
import Testing
@testable import SkyDriveCore

private func lib() -> CommandSuggester {
    CommandSuggester(commands: [
        CommandDef(id: "app.open", category: "apps", title: "Открыть приложение", slots: ["app": SlotSpec(type: "app")],
                   phrases: ["(открой|запусти|включи) [приложение] {app}"], steps: []),
        CommandDef(id: "vol.set", category: "system", title: "Громкость", slots: ["n": SlotSpec(type: "percent")],
                   phrases: ["(громкость|звук) на {n}", "(сделай|поставь) громкость {n}"], steps: [], priority: 5),
        CommandDef(id: "br.tab.close", category: "browser", title: "Закрыть вкладку",
                   phrases: ["(закрой|закрыть) (эту|текущую) вкладку", "закрой вкладку"], steps: []),
        CommandDef(id: "appearance.dark", category: "system", title: "Тёмная тема",
                   phrases: ["(включи|поставь) (тёмную|темную) тему"], steps: []),
    ])
}

@Suite("Suggestions while typing")
struct SuggesterTests {
    @Test("the beginning of a phrase finds the phrases that start so")
    func prefix() {
        let s = lib().suggest("закр")
        #expect(s.first?.title == "Закрыть вкладку")
        #expect(s.map(\.text).contains("закрой вкладку"))
        #expect(lib().suggest("гром").first?.text == "громкость на ")
    }

    @Test("a typed phrase offers the values that fit it, installed apps for instance")
    func values() {
        let apps = ["app": ["Chrome", "Calendar", "Notes", "Хром"]]
        let s = lib().suggest("открой c", slotValues: apps)
        #expect(s.map(\.text) == ["открой Chrome", "открой Calendar"] || Set(s.map(\.text)) == ["открой Chrome", "открой Calendar"])
        #expect(s.allSatisfy { $0.kind == .value })
        // all apps when the value has not started
        #expect(lib().suggest("запусти ", slotValues: apps).count == 4)
    }

    @Test("a word inside a phrase finds it too; ё and е are one letter")
    func inside() {
        #expect(lib().suggest("тему").first?.title == "Тёмная тема")
        #expect(lib().suggest("темную").isEmpty == false || lib().suggest("тёмн").isEmpty == false)
    }

    @Test("too short, exact and unknown input suggest nothing")
    func quiet() {
        #expect(lib().suggest("з").isEmpty)
        #expect(lib().suggest("закрой вкладку").allSatisfy { $0.text != "закрой вкладку" })
        #expect(lib().suggest("абракадабра").isEmpty)
        #expect(lib().suggest("закр", limit: 0).isEmpty)
    }

    @Test("patterns expand to the phrase before the first value")
    func expansion() {
        let e = CommandSuggester.expand("(открой|запусти) [пожалуйста] {app} [сейчас]")
        #expect(e.map { $0.words.joined(separator: " ") }.sorted() == ["запусти", "открой"])
        #expect(e.allSatisfy { $0.slot == "app" })
        let f = CommandSuggester.expand("закрой (эту|текущую) вкладку")
        #expect(f.count == 1 && f[0].words == ["закрой", "эту", "вкладку"] && f[0].slot == nil)
        // a broken pattern never crashes
        _ = CommandSuggester.expand("((((") ; _ = CommandSuggester.expand("]]|}{")
    }

    @Test("the real library gives suggestions fast")
    func realLibrary() throws {
        var path = URL(fileURLWithPath: #filePath)
        for _ in 0..<3 { path.deleteLastPathComponent() }
        let dir = path.appendingPathComponent("Commands").resolvingSymlinksInPath()
        var commands: [CommandDef] = []
        for f in (try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)) ?? [] where f.pathExtension == "json" {
            // tables.json, sites.json and _deeplinks.json are not command files
            if let data = try? Data(contentsOf: f), let file = try? JSONDecoder().decode(CommandFile.self, from: data) { commands += file.commands }
        }
        #expect(!commands.isEmpty, "no commands loaded from \(dir.path)")
        guard !commands.isEmpty else { return }
        let sug = CommandSuggester(commands: commands)
        #expect(sug.count > 100)
        let start = Date()
        for q in ["закр", "гром", "откр", "включ", "сделай", "яркость", "найди"] { _ = sug.suggest(q, slotValues: ["app": ["Safari", "Notes"]]) }
        #expect(Date().timeIntervalSince(start) < 3)       // a debug build on a shared runner; the aim is «not pathological»
        #expect(sug.suggest("громк").isEmpty == false)
    }
}

@Suite("Usage numbers")
struct UsageStatsTests {
    private func defaults() -> UserDefaults {
        let name = "skydrive.test.\(UUID().uuidString)"
        let d = UserDefaults(suiteName: name)!
        d.removePersistentDomain(forName: name)
        return d
    }

    @Test("local and model commands are counted apart, per service")
    func counting() {
        let d = defaults()
        let now = Date()
        for _ in 0..<3 { UsageStats.record(service: nil, defaults: d, now: now) }
        UsageStats.record(service: "Groq", defaults: d, now: now)
        UsageStats.record(service: "Groq", defaults: d, now: now)
        UsageStats.record(service: "Gemini", defaults: d, now: now)
        let day = UsageStats.today(defaults: d, now: now)
        #expect(day.local == 3 && day.viaModel == ["Groq": 2, "Gemini": 1] && day.total == 6)
        #expect(UsageStats.summary(day) == "Сегодня: 6 команд · 3 на Mac · 2 через Groq · 1 через Gemini")
    }

    @Test("counters older than a week are removed even after a long break")
    func oldDays() {
        let d = defaults()
        let now = Date()
        let old = Calendar.current.date(byAdding: .day, value: -30, to: now)!
        UsageStats.record(service: nil, defaults: d, now: old)
        #expect(UsageStats.today(defaults: d, now: old).total == 1)
        UsageStats.record(service: nil, defaults: d, now: now)
        #expect(UsageStats.today(defaults: d, now: old).total == 0)
    }

    @Test("a new day starts from zero and an empty day says nothing")
    func days() {
        let d = defaults()
        let now = Date()
        UsageStats.record(service: nil, defaults: d, now: now)
        let tomorrow = Calendar.current.date(byAdding: .day, value: 1, to: now)!
        #expect(UsageStats.today(defaults: d, now: tomorrow) == UsageDay())
        #expect(UsageStats.summary(UsageDay()) == nil)
    }

    @Test("Russian plural of «команда»")
    func plural() {
        func s(_ n: Int) -> String { var d = UsageDay(); d.local = n; return UsageStats.summary(d) ?? "" }
        #expect(s(1).hasPrefix("Сегодня: 1 команда"))
        #expect(s(3).hasPrefix("Сегодня: 3 команды"))
        #expect(s(5).hasPrefix("Сегодня: 5 команд"))
        #expect(s(11).hasPrefix("Сегодня: 11 команд"))
        #expect(s(21).hasPrefix("Сегодня: 21 команда"))
        #expect(s(112).hasPrefix("Сегодня: 112 команд"))
    }
}

@Suite("Usage: service name from the trace")
struct UsageServiceNameTests {
    @Test("the name may have spaces; the model id and the mode follow it")
    func parsing() {
        #expect(UsageStats.serviceName(fromModelCallDetail: "turn 1 Groq meta-llama/llama-4-scout-17b fast") == "Groq")
        #expect(UsageStats.serviceName(fromModelCallDetail: "turn 2 NVIDIA Build meta/llama-3.3-70b-instruct accurate") == "NVIDIA Build")
        #expect(UsageStats.serviceName(fromModelCallDetail: "что-то другое") == nil)
        #expect(UsageStats.serviceName(fromModelCallDetail: "turn 1 fast") == nil)
    }
}

@Suite("Shortcut for the island")
struct HotKeySpecTests {
    @Test("shown the way macOS shows it")
    func display() {
        #expect(HotKeySpec.optionSpace.display == "⌥ Пробел")
        #expect(HotKeySpec(keyCode: 40, modifiers: HotKeySpec.control | HotKeySpec.option).display == "⌃⌥ K")
        #expect(HotKeySpec(keyCode: 96, modifiers: HotKeySpec.command | HotKeySpec.shift).display == "⇧⌘ F5")
        #expect(HotKeySpec(keyCode: 96, modifiers: 0).display == "F5")
        #expect(HotKeySpec(keyCode: 200, modifiers: 0).display == "клавиша 200")
    }

    @Test("a plain letter, shift alone and system shortcuts are refused with a reason")
    func validation() {
        #expect(HotKeySpec.validate(.optionSpace) == .ok)
        #expect(HotKeySpec.validate(HotKeySpec(keyCode: 40, modifiers: 0)) == .needsModifier)
        #expect(HotKeySpec.validate(HotKeySpec(keyCode: 40, modifiers: HotKeySpec.shift)) == .needsModifier)
        #expect(HotKeySpec.validate(HotKeySpec(keyCode: 49, modifiers: HotKeySpec.command)) == .taken("Spotlight"))
        #expect(HotKeySpec.validate(HotKeySpec(keyCode: 49, modifiers: HotKeySpec.control)) == .taken("переключение раскладки"))
        #expect(HotKeySpec.validate(HotKeySpec(keyCode: 12, modifiers: HotKeySpec.command)) == .taken("выход из приложения"))
        #expect(HotKeySpec.validate(HotKeySpec(keyCode: 96, modifiers: 0)) == .ok)              // F5 on its own is fine
        #expect(HotKeySpec.validate(HotKeySpec(keyCode: 255, modifiers: HotKeySpec.option)) == .unusableKey)
        #expect(HotKeySpec(keyCode: 40, modifiers: 0).problem != nil && HotKeySpec.optionSpace.problem == nil)
    }

    @Test("stored and read back; an unknown value is nothing")
    func storing() {
        let name = "skydrive.test.\(UUID().uuidString)"
        let d = UserDefaults(suiteName: name)!
        defer { d.removePersistentDomain(forName: name) }
        #expect(HotKeySpec.stored(in: d) == nil)
        let spec = HotKeySpec(keyCode: 40, modifiers: HotKeySpec.control | HotKeySpec.option)
        HotKeySpec.store(spec, in: d)
        #expect(HotKeySpec.stored(in: d) == spec)
        HotKeySpec.store(nil, in: d)
        #expect(HotKeySpec.stored(in: d) == nil)
        d.set(Data("not json".utf8), forKey: HotKeySpec.defaultsKey)
        #expect(HotKeySpec.stored(in: d) == nil)
    }

    @Test("modifiers outside the four are dropped")
    func masking() {
        #expect(HotKeySpec(keyCode: 49, modifiers: 0xFFFF_FFFF).modifiers == HotKeySpec.command | HotKeySpec.shift | HotKeySpec.option | HotKeySpec.control)
    }
}

@Suite("Version text")
struct AppVersionTextTests {
    @Test("an empty or broken text is no version, never a crash")
    func broken() {
        for text in ["", " ", "v", "-", "+", "-alpha", "1.x", "1.2.3.4", "a.b.c", ".."] { #expect(AppVersion(text) == nil, "text: \(text.debugDescription)") }
        #expect(AppVersion("v0.2.0-beta.3")?.description == "0.2.0-beta.3")
        #expect(AppVersion("1.0")?.description == "1.0.0")
    }
}

@Suite("Arithmetic")
struct MathPrecedenceTests {
    @Test("a minus before a power binds looser, as in school: -2^2 is -4")
    func unaryMinus() {
        #expect(MathEval.evaluate("-2^2") == -4)
        #expect(MathEval.evaluate("(-2)^2") == 4)
        #expect(MathEval.evaluate("2^-2") == 0.25)
        #expect(MathEval.evaluate("2^3^2") == 512)               // right to left
        #expect(MathEval.evaluate("-2*3") == -6)
        #expect(MathEval.evaluate("5-3") == 2)
        #expect(MathEval.evaluate("5 - -3") == 8)
        #expect(MathEval.evaluate("2^10") == 1024)
    }

    @Test("brackets group: they were dropped as punctuation, so (2+3)*4 came out as 14")
    func brackets() {
        #expect(MathEval.evaluate("(2+3)*4") == 20)
        #expect(MathEval.evaluate("2*(3+4)") == 14)
        #expect(MathEval.evaluate("(1+2)*(3+4)") == 21)
        #expect(MathEval.evaluate("( 2 + 3 ) * 4") == 20)
        #expect(MathEval.evaluate("скобка открывается 2 плюс 3 скобка закрывается умножить на 4") == 20)
        #expect(MathEval.evaluate("-(2)^2") == -4)
        #expect(MathEval.evaluate("(2+3") == nil)          // an unclosed bracket is no answer
        #expect(MathEval.evaluate("2+3)") == nil)
    }
}

@Suite("Early deaths at launch")
struct CrashGuardTests {
    private func defaults() -> UserDefaults {
        let name = "skydrive.test.\(UUID().uuidString)"
        let d = UserDefaults(suiteName: name)!
        d.removePersistentDomain(forName: name)
        return d
    }

    @Test("two launches in a row that never reached health switch the safe mode on")
    func streak() {
        let d = defaults()
        #expect(CrashGuard.begin(defaults: d) == 0)                    // the first launch ever
        #expect(CrashGuard.begin(defaults: d) == 1)                    // the first one never got healthy
        #expect(!CrashGuard.needsSafeMode(streak: 1))
        let third = CrashGuard.begin(defaults: d)
        #expect(third == 2 && CrashGuard.needsSafeMode(streak: third))
    }

    @Test("a launch that lived, or was quit by the person, clears the count")
    func healthy() {
        let d = defaults()
        CrashGuard.begin(defaults: d)
        CrashGuard.begin(defaults: d)
        CrashGuard.markHealthy(defaults: d)
        #expect(CrashGuard.begin(defaults: d) == 0)
        CrashGuard.markHealthy(defaults: d)
        #expect(CrashGuard.begin(defaults: d) == 0)
    }

    @Test("after the safe mode is applied the next healthy launch starts clean")
    func recovery() {
        let d = defaults()
        for _ in 0..<3 { CrashGuard.begin(defaults: d) }
        CrashGuard.markHealthy(defaults: d)
        #expect(CrashGuard.begin(defaults: d) == 0)
    }
}

@Suite("Own routines")
struct UserRoutineTests {
    private func work() -> UserRoutine {
        UserRoutine(id: "ab12cd34", phrase: "  Режим (работы)  ", steps: [
            RoutineStep(kind: .dnd, value: "on"),
            RoutineStep(kind: .volume, value: "20"),
            RoutineStep(kind: .openApp, value: "com.apple.dt.Xcode", label: "Открыть Xcode"),
            RoutineStep(kind: .openURL, value: "https://figma.com", label: "Открыть figma.com"),
            RoutineStep(kind: .theme, value: "dark"),
        ])
    }

    @Test("a routine becomes one command with every argument written out")
    func compiled() throws {
        let file = RoutineCompiler.compile([work()])
        #expect(file.commands.count == 1)
        let c = try #require(file.commands.first)
        #expect(c.id == "user.routine.ab12cd34" && c.title == "Режим работы" && c.origin == "user")
        #expect(c.phrases.first == "Режим работы")
        #expect(c.phrases.contains { $0.contains("[режим|сценарий] Режим работы") })
        #expect(c.steps.map(\.op) == ["dnd.set", "vol.set", "app.open", "url.open", "appearance.set"])
        #expect(c.steps[2].args?["app"] == "com.apple.dt.Xcode" && c.steps[1].args?["value"] == "20")
        #expect(Set(c.steps.compactMap(\.id)).count == 5)           // ids are unique inside the command
        #expect(c.slots == nil)                                      // nothing is left to be guessed from speech
    }

    @Test("pattern characters in a phrase never reach the pattern")
    func cleaning() {
        #expect(RoutineCompiler.cleanPhrase("  (режим|работы) [x] {app}\n") == "режим работы x app")
        #expect(RoutineCompiler.cleanPhrase("") == "")
        let r = UserRoutine(id: "1", phrase: "а | б", steps: [RoutineStep(kind: .dnd, value: "on")])
        #expect(RoutineCompiler.compile([r]).commands.first?.phrases.first == "а б")
    }

    @Test("what cannot run is named, and left out")
    func problems() {
        #expect(RoutineCompiler.problems(work()).isEmpty)
        #expect(!RoutineCompiler.problems(UserRoutine(phrase: "", steps: [])).isEmpty)
        let bad = UserRoutine(id: "x", phrase: "тест", steps: [
            RoutineStep(kind: .volume, value: "150"), RoutineStep(kind: .openURL, value: "javascript:alert(1)"),
            RoutineStep(kind: .openURL, value: "file:///etc/passwd"), RoutineStep(kind: .openApp, value: ""),
            RoutineStep(kind: .theme, value: "blue"), RoutineStep(kind: .dnd, value: "maybe"),
        ])
        #expect(RoutineCompiler.problems(bad).count == 6)
        #expect(RoutineCompiler.compile([bad]).commands.isEmpty)
        #expect(RoutineCompiler.problems(UserRoutine(phrase: String(repeating: "я", count: 61), steps: [RoutineStep(kind: .dnd, value: "on")])).count == 1)
    }

    @Test("two routines on one phrase: the first one wins")
    func duplicates() {
        let a = UserRoutine(id: "a", phrase: "Работа", steps: [RoutineStep(kind: .dnd, value: "on")])
        let b = UserRoutine(id: "b", phrase: "работа", steps: [RoutineStep(kind: .dnd, value: "off")])
        #expect(RoutineCompiler.compile([a, b]).commands.map(\.id) == ["user.routine.a"])
    }

    @Test("saved and read back; no routine means no command file left behind")
    func store() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("skydrive-routines-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = RoutineStore(root: dir)
        #expect(store.load().isEmpty)
        let routine = work()
        try store.save([routine])
        #expect(store.load() == [routine])
        let data = try Data(contentsOf: dir.appendingPathComponent("commands/routines.json"))
        #expect(try JSONDecoder().decode(CommandFile.self, from: data).commands.count == 1)
        try store.save([])
        #expect(!FileManager.default.fileExists(atPath: dir.appendingPathComponent("commands/routines.json").path))
    }
}

@Suite("Shield list, release notes, environment keys")
struct SmallSafetyTests {
    @Test("a line with dots and no spaces is an app, anything else a piece of a window title")
    func shieldParse() {
        let p = ShieldList.parse("com.bank.app\nМой банк, Tinkoff\n\n  com.bank.app  \n.bad\nsite.example.\n")
        #expect(p.bundles == ["com.bank.app"])
        #expect(p.titles == ["Мой банк", "Tinkoff", ".bad", "site.example."])
        #expect(ShieldList.parse("").bundles.isEmpty && ShieldList.parse("   \n ").titles.isEmpty)
        #expect(ShieldList.parse(String(repeating: "я", count: 200)).titles.isEmpty)
    }

    @Test("stored where the shield looks, and read back")
    func shieldStore() {
        let name = "skydrive.test.\(UUID().uuidString)"
        let d = UserDefaults(suiteName: name)!
        defer { d.removePersistentDomain(forName: name) }
        ShieldList.store("com.bank.app\nМой банк", in: d)
        #expect(d.stringArray(forKey: "skydrive.shield.bundles") == ["com.bank.app"])
        #expect(d.stringArray(forKey: "skydrive.shield.titles") == ["Мой банк"])
        #expect(ShieldList.stored(in: d) == "com.bank.app\nМой банк")
        ShieldList.store("", in: d)
        #expect(d.stringArray(forKey: "skydrive.shield.bundles") == nil && d.stringArray(forKey: "skydrive.shield.titles") == nil)
    }

    @Test("the first changes of a release, without list marks, headings and checksums")
    func notes() {
        let text = "## Что нового\n- Поправил громкость\n* Добавил сценарии\n\nsha256: abcdef\nhttps://example.com\n- Быстрее старт\n- Четвёртое"
        #expect(ReleaseNotes.changes(text) == ["Поправил громкость", "Добавил сценарии", "Быстрее старт"])
        #expect(ReleaseNotes.announcement(version: "0.2.0", notes: text) == "Обновление 0.2.0: Поправил громкость; Добавил сценарии; Быстрее старт")
        #expect(ReleaseNotes.announcement(version: "0.2.0", notes: "") == "Обновление 0.2.0 готово")
        #expect(ReleaseNotes.changes(String(repeating: "я", count: 200), limit: 1).first?.count == 91)
    }

    @Test("a key from the environment is only for the service's own address")
    func environmentKey() {
        #expect(ProviderCatalog.mayUseEnvironmentKey(provider: .groq, baseURL: "https://api.groq.com/openai/v1"))
        #expect(!ProviderCatalog.mayUseEnvironmentKey(provider: .groq, baseURL: "https://evil.example/v1"))
        #expect(!ProviderCatalog.mayUseEnvironmentKey(provider: .custom, baseURL: "https://api.openai.com/v1"))
        #expect(!ProviderCatalog.mayUseEnvironmentKey(provider: .local, baseURL: "http://localhost:11434/v1"))
        #expect(!ProviderCatalog.mayUseEnvironmentKey(provider: .openAI, baseURL: "не адрес"))
    }
}

@Suite("Script targets")
struct ScriptTargetsTests {
    @Test("the apps a script talks to are read from its text")
    func targets() {
        #expect(ScriptTargets.names(in: #"tell application "Finder" to activate"#) == ["Finder"])
        #expect(ScriptTargets.names(in: "tell application \"Safari\"\nend tell\ntell application \"Notes\" to activate\ntell application \"Safari\" to quit") == ["Safari", "Notes"])
        #expect(ScriptTargets.names(in: #"tell application id "com.apple.Music" to play"#) == ["com.apple.Music"])
        #expect(ScriptTargets.names(in: #"tell application "System Events" to keystroke "v""#) == ["System Events"])
        #expect(ScriptTargets.names(in: "set volume output volume 20").isEmpty)
        #expect(ScriptTargets.names(in: "").isEmpty)
    }
}

@Suite("Exchange rates")
struct CurrencyRatesTests {
    private let sample = #"{"result":"success","time_last_update_unix":1766275201,"rates":{"USD":1,"EUR":0.85,"KZT":500,"RUB":80,"GBP":0.75,"CNY":7,"JPY":150,"TRY":40,"PLN":4,"UAH":42,"CHF":0.8,"BAD":-1,"WORSE":"x"}}"#

    @Test("the rates the service sends are read; a bad answer is nothing")
    func parsing() throws {
        let r = try #require(CurrencyRates.parse(Data(sample.utf8)))
        #expect(r.perUSD["KZT"] == 500 && r.perUSD["EUR"] == 0.85 && r.perUSD["BAD"] == nil && r.perUSD["WORSE"] == nil)
        #expect(r.date == Date(timeIntervalSince1970: 1766275201))
        #expect(CurrencyRates.parse(Data(#"{"result":"error","rates":{}}"#.utf8)) == nil)
        #expect(CurrencyRates.parse(Data("не json".utf8)) == nil)
        #expect(CurrencyRates.parse(Data(#"{"result":"success","rates":{"USD":1,"EUR":0.9}}"#.utf8)) == nil)     // too few to be the real table
    }

    @Test("a conversion goes through the dollar, in either direction, and a missing rate is nil")
    func converting() throws {
        let r = try #require(CurrencyRates.parse(Data(sample.utf8)))
        #expect(r.convert(350, from: "usd", to: "kzt") == 175_000)
        #expect(r.convert(175_000, from: "kzt", to: "usd") == 350)
        #expect(r.convert(100, from: "eur", to: "rub") == 100 / 0.85 * 80)
        #expect(r.convert(1, from: "usd", to: "xyz") == nil)
        #expect(r.convert(5, from: "KZT", to: "kzt") == 5)
    }

    @Test("rates older than half a day are stale; they are kept between launches")
    func keeping() throws {
        let r = try #require(CurrencyRates.parse(Data(sample.utf8)))
        #expect(r.isStale(now: r.date.addingTimeInterval(13 * 3600)) && !r.isStale(now: r.date.addingTimeInterval(11 * 3600)))
        let name = "skydrive.test.\(UUID().uuidString)"
        let d = UserDefaults(suiteName: name)!
        defer { d.removePersistentDomain(forName: name) }
        #expect(CurrencyRates.stored(in: d) == nil)
        r.store(in: d)
        #expect(CurrencyRates.stored(in: d) == r)
        #expect(r.dateNote.hasPrefix("курс на "))
    }
}

@Suite("Timer in the island")
struct TimerFormatTests {
    @Test("minutes and seconds, hours when there are some, never negative")
    func format() {
        #expect(TimerFormat.countdown(seconds: 299) == "4:59")
        #expect(TimerFormat.countdown(seconds: 5) == "0:05")
        #expect(TimerFormat.countdown(seconds: 3600) == "1:00:00")
        #expect(TimerFormat.countdown(seconds: 3725) == "1:02:05")
        #expect(TimerFormat.countdown(seconds: -4) == "0:00")
        let end = Date(timeIntervalSince1970: 1000)
        #expect(TimerFormat.remaining(until: end, now: Date(timeIntervalSince1970: 999.2)) == 1)
        #expect(TimerFormat.remaining(until: end, now: Date(timeIntervalSince1970: 1001)) == 0)
    }
}

@Suite("Card button with a list")
struct ConfirmationLabelsTests {
    @Test("the count and the noun agree, the verb comes from the action")
    func labels() {
        #expect(ConfirmationLabels.primary(action: "Закрыть вкладки: 9 (все)", selected: 8, total: 9) == "Закрыть 8 вкладок")
        #expect(ConfirmationLabels.primary(action: "Закрыть вкладки: 9", selected: 1, total: 9) == "Закрыть 1 вкладку")
        #expect(ConfirmationLabels.primary(action: "Закрыть вкладки: 9", selected: 3, total: 9) == "Закрыть 3 вкладки")
        #expect(ConfirmationLabels.primary(action: "Закрыть вкладки: 20", selected: 11, total: 20) == "Закрыть 11 вкладок")
        #expect(ConfirmationLabels.primary(action: "Закрыть вкладки: 30", selected: 21, total: 30) == "Закрыть 21 вкладку")
        #expect(ConfirmationLabels.primary(action: "Закрыть все окна приложения", selected: 2, total: 5) == "Закрыть 2 окна")
        #expect(ConfirmationLabels.primary(action: "Закрыть окно с вкладками: 4", selected: 4, total: 4) == "Закрыть 4 вкладки")
        #expect(ConfirmationLabels.primary(action: "Переместить файлы", selected: 2, total: 2) == "Переместить")
        #expect(ConfirmationLabels.primary(action: "Что-то странное", selected: 1, total: 3) == "Подтвердить: 1 из 3")
    }
}

@Suite("Answer shown while it is written")
struct PartialAnswerTests {
    @Test("a string of a half-written object is read as far as it has come")
    func partial() {
        #expect(PartialJSON.stringValue(forKey: "text", in: #"{"text":"Привет, как"#) == "Привет, как")
        #expect(PartialJSON.stringValue(forKey: "text", in: #"{"text":"Привет, как дела?"}"#) == "Привет, как дела?")
        #expect(PartialJSON.stringValue(forKey: "text", in: #"{"text":""#) == "")
        #expect(PartialJSON.stringValue(forKey: "text", in: #"{"tex"#) == nil)
        #expect(PartialJSON.stringValue(forKey: "text", in: #"{"text"#) == nil)
        #expect(PartialJSON.stringValue(forKey: "text", in: "") == nil)
        #expect(PartialJSON.stringValue(forKey: "text", in: #"{"artifact":"длинный \"текст\", {не ключ}","text":"ответ"#) == "ответ")
        #expect(PartialJSON.stringValue(forKey: "text", in: #"{"n":12,"o":{"text":"вложенный"},"text":"верхний"}"#) == "верхний")
        #expect(PartialJSON.stringValue(forKey: "text", in: #"{"n":[1,2,{"x":"}"}],"text":"после"#) == "после")
        #expect(PartialJSON.stringValue(forKey: "text", in: #"{"other":"x"}"#) == nil)
    }

    @Test("escapes: quotes, line breaks, unicode; one cut in half waits for the rest")
    func escapes() {
        #expect(PartialJSON.stringValue(forKey: "text", in: #"{"text":"a\"b\\c\nd\t\/e"#) == "a\"b\\c\nd\t/e")
        #expect(PartialJSON.stringValue(forKey: "text", in: #"{"text":"\u041f\u0440\u0438"#) == "При")
        #expect(PartialJSON.stringValue(forKey: "text", in: #"{"text":"ab\u04"#) == "ab")
        #expect(PartialJSON.stringValue(forKey: "text", in: #"{"text":"ab\"#) == "ab")
        #expect(PartialJSON.stringValue(forKey: "text", in: #"{"text":"x\ud83d"#) == "x")                    // half of a pair waits
        #expect(PartialJSON.stringValue(forKey: "text", in: #"{"text":"x\ud83d\ude00y"#) == "x😀y")
    }

    @Test("any cut of a real argument list gives a prefix of the final text, growing and never shrinking")
    func everyCut() {
        let whole = #"{"text":"Привет! Я открыл «Заметки» и написал \"план\"\nна день 😀","artifact":"x"}"#
        let final = "Привет! Я открыл «Заметки» и написал \"план\"\nна день 😀"
        var previous = ""
        var index = whole.startIndex
        while index < whole.endIndex {
            index = whole.index(after: index)
            let text = PartialJSON.stringValue(forKey: "text", in: String(whole[..<index])) ?? ""
            #expect(final.hasPrefix(text), "cut: \(whole[..<index])")
            #expect(text.unicodeScalars.count >= previous.unicodeScalars.count)
            previous = text
        }
        #expect(previous == final)
    }

    @Test("the decoder passes the text on piece by piece, and the finished call still arrives whole")
    func decoderStreams() throws {
        let d = OpenAIStreamDecoder(streamsReply: true)
        let pieces = [#"{\"te"#, #"xt\":\"При"#, #"вет, "#, #"мир\"}"#]
        var deltas = ""
        var calls: [ToolCall] = []
        for (n, piece) in pieces.enumerated() {
            let head = n == 0 ? #""id":"c1","function":{"name":"reply","arguments":"# : #""function":{"arguments":"#
            let payload = #"{"choices":[{"delta":{"tool_calls":[{"index":0,"# + head + "\"" + piece + #""}}]}}]}"#
            for e in try d.feed(payload) {
                if case .replyDelta(let t) = e { deltas += t }
                if case .toolCall(let c) = e { calls.append(c) }
            }
        }
        for e in try d.feed(#"{"choices":[{"delta":{},"finish_reason":"tool_calls"}]}"#) { if case .toolCall(let c) = e { calls.append(c) } }
        #expect(deltas == "Привет, мир")
        #expect(calls.count == 1 && calls[0].input.object?["text"]?.string == "Привет, мир")
        // without the switch, no pieces: the recorded-stream tests keep their exact event lists
        let quiet = OpenAIStreamDecoder()
        let first = try quiet.feed(#"{"choices":[{"delta":{"tool_calls":[{"index":0,"id":"c","function":{"name":"reply","arguments":"{\"text\":\"x"}}]}}]}"#)
        #expect(first.isEmpty)
    }
}

@Suite("Audit fixes: secrets, key names, links")
struct AuditFixPureTests {
    @Test("the word «пароль» in an ordinary sentence is fine; a password written next to it, a card or a pin never")
    func secretText() {
        #expect(!SecretText.mentionsSecret("Забыл пароль от почты, помоги восстановить"))
        #expect(!SecretText.mentionsSecret("Please reset my password when you can"))
        #expect(SecretText.mentionsSecret("мой пароль qwerty123"))
        #expect(SecretText.mentionsSecret("пароль: hunter"))
        #expect(SecretText.mentionsSecret("password = hunter2"))
        #expect(SecretText.mentionsSecret("пароль это Zx9!kLm"))
        #expect(SecretText.mentionsSecret("вот пароль, Tr0ub4dor&3"))
        #expect(SecretText.mentionsSecret("мой cvv 123"))
        #expect(SecretText.mentionsSecret("номер карты такой-то"))
        #expect(SecretText.mentionsSecret("пин-код от сейфа"))
        #expect(!SecretText.mentionsSecret("Привет, как дела?"))
    }

    @Test("enter, esc, Cmd+T and the like are read as the key table spells them")
    func keyNames() {
        #expect(KeyComboAliases.canonical(combo: "Cmd+T") == "cmd+t")
        #expect(KeyComboAliases.canonical(combo: "enter") == "return")
        #expect(KeyComboAliases.canonical(combo: "Esc") == "escape")
        #expect(KeyComboAliases.canonical(combo: "Alt+Shift+Backspace") == "option+shift+delete")
        #expect(KeyComboAliases.canonical(combo: "Control+⌘+Left") == "ctrl+cmd+left")
        #expect(KeyComboAliases.canonical(combo: "cmd+ArrowRight") == "cmd+right")
        #expect(KeyComboAliases.canonical(combo: "cmd+") == "cmd")
    }

    @Test("the model may open the web, mail and a bare address; nothing with another scheme")
    func openTargets() {
        for ok in ["https://apple.com", "HTTP://example.org/a?b=1", "apple.com", "apple.com/page", "localhost:3000", "localhost:3000/x", "mailto:a@b.c", "192.168.0.1:8080"] {
            #expect(OpenTargetSafety.isAllowed(ok), "should be allowed: \(ok)")
        }
        for bad in ["file:///etc/passwd", "javascript:alert(1)", "data:text/html,x", "ssh://host", "tel:+123", "x-apple.systempreferences:com.apple.preference", "smb://nas/share", "vnc://h", "ftp://h/f", "", "   ", "a\nb"] {
            #expect(!OpenTargetSafety.isAllowed(bad), "should be refused: \(bad.debugDescription)")
        }
    }
}

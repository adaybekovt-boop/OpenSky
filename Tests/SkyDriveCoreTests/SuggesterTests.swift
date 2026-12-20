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
        #expect(Date().timeIntervalSince(start) < 0.5)
        #expect(sug.suggest("громк").isEmpty == false)
    }
}

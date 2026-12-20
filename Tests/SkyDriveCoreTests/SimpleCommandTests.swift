import Foundation
import Testing
@testable import SkyDriveCore

@Suite("With a model, the algorithm keeps only plain commands")
struct SimpleCommandTests {
    private func router(model: Bool) -> CommandRouter {
        let app = AppEntry(bundleID: "com.brave.Browser", englishName: "Brave Browser", localizedName: "Brave Browser", aliases: ["Brave", "Брейв"],
                           appURL: URL(fileURLWithPath: "/Applications/Brave Browser.app"), urlSchemes: [], hasScriptingDictionary: true)
        return CommandRouter(catalog: AppCatalog(entries: [app]),
                             library: CommandLibrary.load(includeUser: false, knownOps: OpRegistry.allKnownOps),
                             policy: RoutingPolicy(simpleOnly: model))
    }

    @Test("plain commands stay local, also long but unambiguous ones")
    func plainStaysLocal() {
        let r = router(model: true)
        for s in ["Запусти, пожалуйста, Brave.", "сделай громкость 30", "выключи звук", "следующая вкладка", "закрой эту вкладку",
                  "Пожалуйста, сделай мне громкость на этом компьютере примерно сорок процентов.", "напомни выпить воды через час",
                  "выдели весь текст и скопируй его", "глянь сколько там процентов зарядки осталось"] {
            #expect(r.route(s) != nil, "\(s) should stay local")
        }
    }

    @Test("a sentence an open slot swallowed, a back-reference, a thinking verb and talk go to the model")
    func tasksGoToModel() {
        let r = router(model: true)
        for s in ["такая, чтобы была спокойная, приятная песня. Джемини уже открыт. Просто подготовь промпт. И чтобы такая спокойная, приятная песня",
                  "сравни эти две вкладки", "Я говорил про песню в Gemini", "Ну и теперь в название папки впиши тест и дату.",
                  "найди на этой странице слово цена"] {
            #expect(r.route(s) == nil, "\(s) should go to the model")
        }
    }

    @Test("without a model nothing changes: the library still answers")
    func noModelUnchanged() {
        #expect(router(model: false).route("сравни эти две вкладки") != nil)
    }
}

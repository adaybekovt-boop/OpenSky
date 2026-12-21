import Foundation
import Testing
@testable import SkyDriveCore

func astraApps() -> AppCatalog {
    let rows = [
        ("com.brave.Browser", "Brave", "Брейв"), ("com.apple.Safari", "Safari", "Сафари"),
        ("ru.keepcoder.Telegram", "Telegram", "Телеграм"), ("com.apple.Notes", "Notes", "Заметки"),
        ("com.apple.finder", "Finder", "Файндер")
    ]
    return AppCatalog(entries: rows.map { id, name, alias in
        AppEntry(bundleID: id, englishName: name, localizedName: name, aliases: [name, alias],
                 appURL: URL(fileURLWithPath: "/fixture/\(name).app"), urlSchemes: [], hasScriptingDictionary: false)
    })
}

let astraLibrary = CommandLibrary.load(includeUser: false, knownOps: OpRegistry.allKnownOps)

@Suite struct AstraRoutingTests {
    let router = CommandRouter(catalog: astraApps(), library: astraLibrary)

    @Test func targetSurvivesNormalization() throws {
        router.policy.simpleOnly = true
        for (raw, browser, host) in [
            ("Так, открой новую вкладку YouTube", "", "www.youtube.com"),
            ("Скай, открой, пожалуйста, новую вкладку ютьюб!", "", "www.youtube.com"),
            ("Создай новую вкладку GitHub в Safari", "com.apple.Safari", "github.com"),
            ("Открой в Брейве новую вкладку с ютубом", "com.brave.Browser", "www.youtube.com"),
            ("Открой в новой вкладке example.org", "", "example.org"),
            ("Открой Safari, нет, открой новую вкладку YouTube", "", "www.youtube.com"),
            ("Открой ютуб в новой вкладке", "", "www.youtube.com")
        ] {
            let plan = try #require(router.route(raw), "\(raw)")
            #expect(plan.steps.count == 1)
            guard case .op(let call) = plan.steps.first?.action else { Issue.record("\(raw)"); continue }
            #expect(call.name == "br.tab.new")
            #expect(call["browser"] == browser, "\(raw)")
            #expect(URL(string: call["url"] ?? "")?.host == host, "\(raw)")
        }
    }

    @Test func keepSiteThroughSearch() throws {
        let p = try #require(router.route("Так, открой новую вкладку YouTube и найди северное сияние"))
        #expect(p.steps.count == 1)
        guard case .op(let op) = p.steps.first?.action else { Issue.record("ожидалась вкладка"); return }
        let url = URLComponents(string: op["url"] ?? "")
        #expect(op.name == "br.tab.new")
        #expect(url?.host == "www.youtube.com")
        #expect(url?.queryItems == [URLQueryItem(name: "search_query", value: "северное сияние")])
    }

    @Test func neverDropUnknownTargetOrOrdinal() {
        for raw in ["Открой новую вкладку вымышленныйресурс", "Не открывай новую вкладку YouTube",
                    "Как открыть новую вкладку YouTube?", "Открой новую вкладку YouTube в Несуществующем",
                    "Открой Brave, найди на YouTube ролик про Mac и включи второй"] {
            let actions = router.route(raw)?.steps.map { ExecutionEngine.describe($0.action).0 } ?? []
            #expect(actions.allSatisfy { $0 == "say" || $0 == "reply" }, "\(raw): \(actions)")
        }
        let p = router.route("Открой новую вкладку")
        #expect(p?.commandID == "br.tab.new")
        #expect(router.route("Перейди на вкладку с заголовком отчёт")?.commandID != "br.tab.new_site")
    }
}

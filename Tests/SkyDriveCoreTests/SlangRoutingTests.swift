import Foundation
import Testing
@testable import SkyDriveCore

/// People mix Russian and English and speak in the slang of their work: the real router on a test catalog of apps,
/// each phrase → the command it must reach. Only wording that means exactly one existing command is listed here.
private func slangCatalog() -> AppCatalog {
    func e(_ id: String, _ en: String, _ ru: String, _ aliases: [String]) -> AppEntry {
        AppEntry(bundleID: id, englishName: en, localizedName: ru, aliases: aliases,
                 appURL: URL(fileURLWithPath: "/Applications/\(en).app"), urlSchemes: [], hasScriptingDictionary: true)
    }
    return AppCatalog(entries: [
        e("com.brave.browser", "Brave Browser", "Brave Browser", ["Brave", "Brave Browser", "Брейв", "Брэйв"]),
        e("com.google.Chrome", "Google Chrome", "Google Chrome", ["Chrome", "Хром", "Google Chrome"]),
        e("com.apple.Safari", "Safari", "Safari", ["Safari", "Сафари"]),
        e("com.apple.Notes", "Notes", "Заметки", ["Notes", "Заметки"]),
        e("com.apple.finder", "Finder", "Finder", ["Finder", "Файндер"]),
        e("ru.keepcoder.Telegram", "Telegram", "Telegram", ["Telegram", "Телеграм", "Телега"]),
        e("com.microsoft.VSCode", "Visual Studio Code", "Visual Studio Code", ["VS Code", "VSCode", "Visual Studio Code"]),
        e("com.spotify.client", "Spotify", "Spotify", ["Spotify", "Спотифай"]),
    ])
}

@Suite("Mixed speech and work slang reach the right commands")
struct SlangRoutingTests {
    private func router() -> CommandRouter {
        CommandRouter(catalog: slangCatalog(), library: CommandLibrary.load(includeUser: false, knownOps: OpRegistry.allKnownOps))
    }

    private func firstOp(_ plan: ExecutionPlan?) -> OpCall? {
        for step in plan?.steps ?? [] { if case .op(let c) = step.action { return c } }
        return nil
    }

    @Test("the library has no schema issues with the new wording")
    func noIssues() {
        let lib = CommandLibrary.load(includeUser: false, knownOps: OpRegistry.allKnownOps)
        #expect(lib.issues.isEmpty, "\(lib.issues)")
    }

    @Test("slang for windows, timers, media, screenshots, sharing, mute and themes")
    func everyday() {
        let r = router()
        let cases: [(String, String)] = [
            ("сплитни экран влево", "win.left"), ("сплитни экран вправо", "win.right"),
            ("сплитни окно слева", "win.left"), ("сплитни окно справа", "win.right"),
            ("снапни окно вправо", "win.right"), ("сделай сплит влево", "win.left"), ("split screen left", "win.left"),
            ("сплитни экран с Safari", "win.split_with"),
            ("разверни окно на фулл", "win.fullscreen"), ("минимайзни окно", "win.minimize"),
            ("запушь таймер на 10 минут", "timer.start"), ("стартани таймер на 10 минут", "timer.start"),
            ("запушь мне таймер на полчаса", "timer.start"),
            ("стопни таймер", "timer.cancel"), ("убей таймер", "timer.cancel"),
            ("скипни трек", "media.next"), ("скипай трек", "media.next"), ("скипни назад", "media.prev"),
            ("запаузь музыку", "media.pause"), ("паузни", "media.pause"), ("плейни музыку", "media.play"),
            ("закинь скриншот в Telegram", "screenshot.to_app"), ("кинь скриншот в Telegram", "screenshot.to_app"),
            ("скинь скриншот в Telegram", "screenshot.to_app"), ("скинь скрин в телегу", "screenshot.to_app"),
            ("скинь скриншот области в телеграм", "screenshot.area_to_app"),
            ("закинь скриншот в буфер", "screenshot.clipboard"), ("кинь скриншот в буфер обмена", "screenshot.clipboard"),
            ("скринни область", "screenshot.area"), ("скринни окно", "screenshot.window"), ("скринни экран", "screenshot.full"),
            ("зашерь ссылку", "br.tab.copy_url"), ("поделись ссылкой", "br.tab.copy_url"),
            ("скопируй ссылку на страницу", "br.tab.copy_url"), ("скопируй юрл", "br.tab.copy_url"),
            ("рефрешни", "br.tab.reload"), ("релоадни страницу", "br.tab.reload"), ("закрой этот таб", "br.tab.close"),
            ("размьюти звук", "vol.unmute"), ("сделай мьют", "vol.mute"),
            ("включи дарк мод", "appearance.dark"), ("включи лайт мод", "appearance.light"),
            ("лончни Safari", "app.open"), ("килль Safari", "app.force_quit"), ("рестартани Safari", "app.restart"),
            ("гуглани погоду", "web.google"),
        ]
        for (phrase, id) in cases {
            let plan = r.route(phrase)
            #expect(plan?.commandID == id, "«\(phrase)» → \(plan?.commandID ?? plan?.routeName ?? "nil"), ожидалось \(id)")
        }
    }

    @Test("«закинь скриншот в Telegram»: a screenshot to the clipboard, then Telegram opens; nothing is sent")
    func screenshotToApp() {
        let plan = router().route("закинь скриншот в Telegram")
        #expect(plan?.commandID == "screenshot.to_app")
        let ops = (plan?.steps ?? []).map { step -> String in
            switch step.action {
            case .op(let c): return c.name + "(" + (c.args["mode"] ?? "") + ")"
            case .openApp(let a): return "open " + a.bundleID
            default: return "?"
            }
        }
        #expect(ops == ["screenshot.take(clipboard)", "open ru.keepcoder.Telegram"])
        #expect(plan?.say?.contains("Telegram") == true)
        let firstID = plan?.steps.first?.id ?? "-"
        #expect(plan?.steps.last?.dependsOn == [firstID])
    }

    @Test("«сплитни экран с Safari»: this window left, Safari opened and put right; also inside «открой … и …»")
    func splitWith() {
        let r = router()
        let plan = r.route("сплитни экран с Safari")
        #expect(plan?.commandID == "win.split_with")
        let actions = (plan?.steps ?? []).compactMap { step -> String? in
            guard case .op(let c) = step.action, c.name == "win.action" else { return nil }
            return (c.args["action"] ?? "") + ":" + (c.args["app"] ?? "")
        }
        #expect(actions == ["left:front", "right:com.apple.Safari"])
        let both = r.route("открой VS Code и сплитни экран с Safari")
        #expect(both?.steps.count == 4)
    }

    @Test("tab phrases with «в сафари» / «в Safari» reach the tab commands with Safari chosen; Firefox has no tab backend")
    func tabsInSafari() {
        let r = router()
        let cases: [(String, String)] = [
            ("закрой вкладку в Safari", "br.tab.close"), ("в сафари закрой вкладку", "br.tab.close"),
            ("закрой все вкладки в Safari", "br.tabs.close_all"), ("закрой остальные вкладки в сафари", "br.tabs.close_others"),
            ("следующая вкладка в Safari", "br.tab.next"), ("обнови страницу в Safari", "br.tab.reload"),
            ("какие вкладки открыты в Safari", "br.tabs.list"), ("закрой вкладки youtube в Safari", "br.tabs.close_site"),
            ("перейди на вкладку с отчётом в Safari", "br.tab.goto_title"), ("переключись на третью вкладку в Safari", "br.tab.goto_index"),
            ("скопируй адрес страницы в Safari", "br.tab.copy_url"), ("закрепи вкладку в Safari", "br.tab.pin"),
            ("открой новое окно в Safari", "br.window.new"), ("открой новую вкладку в Safari", "br.tab.new"),
            ("закрой дубликаты вкладок в Safari", "br.tabs.close_duplicates"),
        ]
        for (phrase, id) in cases {
            let plan = r.route(phrase)
            #expect(plan?.commandID == id, "«\(phrase)» → \(plan?.commandID ?? plan?.routeName ?? "nil"), ожидалось \(id)")
            let browser = firstOp(plan)?.args["browser"]
            #expect(browser == "com.apple.Safari", "«\(phrase)»: браузер \(browser ?? "nil")")
        }
        // the same phrases still work without a browser named, and for Chromium by name
        let plain = firstOp(r.route("закрой все вкладки"))
        #expect(r.route("закрой все вкладки")?.commandID == "br.tabs.close_all")
        #expect(plain?.args["browser"] == "")
        #expect(firstOp(r.route("закрой все вкладки в Brave"))?.args["browser"] == "com.brave.browser")
        #expect(firstOp(r.route("закрой все вкладки в браузере"))?.args["browser"] == "")
        #expect(r.route("закрой все вкладки в Firefox")?.commandID != "br.tabs.close_all")
        #expect(r.route("закрой Safari")?.commandID == "app.quit")
    }

    @Test("«закрой все дубликаты вкладок» is its own command (closed at once, «Отменить» brings them back), not «закрой вкладки со словом …»")
    func duplicates() {
        let r = router()
        for phrase in ["закрой все дубликаты вкладок", "закрой дубликаты вкладок", "закрой дубли", "убери дубликаты", "закрой повторяющиеся вкладки",
                       "закрой одинаковые вкладки", "close duplicate tabs", "оставь по одной вкладке на каждую страницу"] {
            let plan = r.route(phrase)
            #expect(plan?.commandID == "br.tabs.close_duplicates", "«\(phrase)» → \(plan?.commandID ?? "nil")")
            #expect(firstOp(plan) == OpCall("br.tabs.close", ["browser": "", "scope": "duplicates", "title": "", "site": ""]))
            #expect(plan?.declaredRisk != .requiresConfirmation)
        }
        #expect(r.route("закрой вкладки про youtube")?.commandID == "br.tabs.close_word")
        #expect(r.route("закрой все вкладки")?.commandID == "br.tabs.close_all")
    }

    @Test("«сохрани все ссылки из этого окна в Заметки» makes a note of the window; a plain note is still a plain note")
    func saveLinks() {
        let r = router()
        for phrase in ["сохрани все ссылки из этого окна в Заметки", "сохрани ссылки из этого окна в заметки", "сохрани все ссылки в заметки",
                       "запиши все ссылки из браузера в заметки", "сделай заметку со ссылками из этого окна", "save all links from this window to Notes"] {
            let plan = r.route(phrase)
            #expect(plan?.commandID == "br.tabs.save_links", "«\(phrase)» → \(plan?.commandID ?? "nil")")
        }
        #expect(firstOp(r.route("сохрани все ссылки из окна Safari в Заметки"))?.args["browser"] == "com.apple.Safari")
        #expect(r.route("запиши в заметки купить молоко")?.commandID == "notes.new")
        #expect(r.route("создай заметку купить хлеб")?.commandID == "notes.new")
    }

    @Test("«переключи на вкладку с Google Docs» goes to the tab by its name")
    func googleDocs() {
        let r = router()
        for phrase in ["переключи на вкладку с Google Docs", "переключись на вкладку с Google Docs", "перейди на вкладку с гугл докс",
                       "переключи меня на вкладку с Google Docs", "switch to the tab with Google Docs"] {
            let op = firstOp(r.route(phrase))
            let title = (op?.args["title"] ?? "").lowercased()
            #expect(op?.name == "br.tab.goto", "«\(phrase)»")
            #expect(title.contains("docs") || title.contains("докс"), "«\(phrase)»: \(title)")
        }
        #expect(firstOp(r.route("в Safari переключи на вкладку с Google Docs"))?.args["browser"] == "com.apple.Safari")
    }

    @Test("a browser with a tab backend is Chromium or Safari, nothing else")
    func tabScriptable() {
        func app(_ id: String) -> AppEntry {
            AppEntry(bundleID: id, englishName: "x", localizedName: "x", aliases: [], appURL: URL(fileURLWithPath: "/x.app"), urlSchemes: [], hasScriptingDictionary: false)
        }
        for id in ["com.apple.Safari", "com.apple.SafariTechnologyPreview", "com.brave.Browser", "com.google.Chrome", "company.thebrowser.Browser"] {
            #expect(app(id).isTabScriptable, "\(id)")
        }
        for id in ["org.mozilla.firefox", "ru.keepcoder.Telegram", "com.apple.finder"] { #expect(!app(id).isTabScriptable, "\(id)") }
    }

    @Test("«аппрувни» and «закоммить» answer a question like «да»; «реджектни» like «нет»; a command is not an answer")
    func approvals() {
        for yes in ["аппрувни", "Аппрувни!", "заапрувь", "approve", "закоммить", "да, аппрувни", "lgtm"] {
            #expect(YesNo.classify(yes) == .yes, "«\(yes)»")
        }
        for no in ["реджектни", "отклони", "reject", "нет, реджект"] { #expect(YesNo.classify(no) == .no, "«\(no)»") }
        #expect(YesNo.classify("аппрувни и отправь маме привет") != .yes)
        #expect(YesNo.classify("закрой вкладку") == .notAnswer)
    }
}

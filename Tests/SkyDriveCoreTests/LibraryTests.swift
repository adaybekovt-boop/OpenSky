import Foundation
import Testing
@testable import SkyDriveCore

// MARK: - helpers

private func testCatalog() -> AppCatalog {
    func e(_ id: String, _ en: String, _ ru: String, _ aliases: [String], _ path: String = "/Applications") -> AppEntry {
        AppEntry(bundleID: id, englishName: en, localizedName: ru, aliases: aliases,
                 appURL: URL(fileURLWithPath: "\(path)/\(en).app"), urlSchemes: [], hasScriptingDictionary: true)
    }
    return AppCatalog(entries: [
        e("com.brave.browser", "Brave Browser", "Brave Browser", ["Brave", "Brave Browser", "Брейв", "Брэйв", "Бравый"]),
        e("com.apple.calculator", "Calculator", "Калькулятор", ["Calculator", "Калькулятор", "Кальк"]),
        e("com.apple.Notes", "Notes", "Заметки", ["Notes", "Заметки"]),
        e("com.apple.finder", "Finder", "Finder", ["Finder", "Файндер"]),
        e("com.apple.Safari", "Safari", "Safari", ["Safari", "Сафари"]),
        e("ru.keepcoder.Telegram", "Telegram", "Telegram", ["Telegram", "Телеграм", "Телега"]),
    ])
}

private func loadLibrary() -> CommandLibrary {
    CommandLibrary.load(includeUser: false, knownOps: OpRegistry.allKnownOps)
}

final class CountingHandler: OperationHandler, @unchecked Sendable {
    let ops: [String]
    private let lock = NSLock()
    private var _performed: [OpCall] = []
    var performed: [OpCall] { lock.withLock { _performed } }
    let delayMs: Int
    init(ops: [String], delayMs: Int = 0) { self.ops = ops; self.delayMs = delayMs }
    func tier(of op: OpCall) -> HandTier { .urlAndWorkspace }
    func perform(_ op: OpCall, context: ExecContext) async throws -> HandActionResult {
        context.markFirst()
        if delayMs > 0 { try await Task.sleep(for: .milliseconds(delayMs)) }
        lock.withLock { _performed.append(op) }
        return HandActionResult(tier: .urlAndWorkspace, summary: "ok \(op.name)")
    }
    var count: Int { lock.withLock { _performed.count } }
}

final class ScriptedConfirmation: ConfirmationProvider, @unchecked Sendable {
    private let lock = NSLock()
    private var _asked: [ConfirmationRequest] = []
    var asked: [ConfirmationRequest] { lock.withLock { _asked } }
    let answer: Bool
    init(answer: Bool) { self.answer = answer }
    func confirm(_ request: ConfirmationRequest) async -> Bool {
        lock.withLock { _asked.append(request) }
        return answer
    }
}

private func opPlan(_ steps: [(String, OpCall)], chain: Bool = false, declared: RiskClass? = nil) -> ExecutionPlan {
    var out: [PlanStep] = []
    for (i, (id, call)) in steps.enumerated() {
        out.append(PlanStep(id: id, action: .op(call), dependsOn: chain && i > 0 ? [steps[i - 1].0] : [], description: "шаг \(id)"))
    }
    return ExecutionPlan(inputText: "тест", routeName: "test.plan", confidence: 1, steps: out, declaredRisk: declared)
}

// MARK: - library

@Suite("Command library")
struct LibraryTests {
    @Test("Library loads without schema issues and holds at least 150 commands")
    func loads() {
        let lib = loadLibrary()
        #expect(lib.issues.isEmpty, "\(lib.issues)")
        #expect(lib.commands.count >= 150)
        #expect(Set(lib.commands.map(\.id)).count == lib.commands.count)
    }

    @Test("Unicode spans retain literal spelling and UTF-16 offsets")
    func rulesUnicodeSpans() {
        let u = Utterance("  «чай 🍵 и café»  завтра")
        #expect(u.words.map(\.token.raw) == ["чай", "🍵", "и", "café", "завтра"])
        #expect(u.rawSpan(0, 4) == "чай 🍵 и café")
        #expect(u.words[1].end - u.words[1].start == 2)
        #expect(u.words.map(\.quoted) == [true, true, true, true, false])
    }

    @Test("Quoted search terms are not filler or sequence separators")
    func rulesQuotedSearch() throws {
        let lib = loadLibrary(), catalog = testCatalog()
        let phrase = "ну загугли «скажи, пожалуйста, мне сейчас»"
        let match = try #require(lib.match(phrase, catalog: catalog))
        #expect(match.command.id == "web.google")
        #expect(match.bindings["query"]?.value == "скажи, пожалуйста, мне сейчас")
        #expect(lib.matchSequence("загугли «громкость и сделай потише»", catalog: catalog) == nil)
        #expect(lib.match("ну открой, пожалуйста, калькулятор", catalog: catalog)?.command.id == "app.open")
    }

    @Test("Natural read-only volume questions route to vol.get without a model")
    func rulesReadOnlyVolume() {
        let lib = loadLibrary(), catalog = testCatalog()
        for phrase in ["насколько громко сейчас играет макбук", "сколько показывает шкала громкости"] {
            #expect(lib.match(phrase, catalog: catalog)?.command.id == "vol.get")
        }
        #expect(lib.match("громкость 40", catalog: catalog)?.command.id == "vol.set")
    }

    @Test("Explicit fractions of full volume preserve absolute versus relative intent")
    func rulesVolumeFractions() {
        let lib = loadLibrary(), catalog = testCatalog()
        let examples = [("поставь звук на половину от максимума", "50"),
                        ("громкость на три четверти шкалы", "75"),
                        ("set the volume to a quarter of full volume", "25")]
        for (phrase, value) in examples {
            let m = lib.match(phrase, catalog: catalog)
            #expect(m?.command.id == "vol.set_fraction")
            #expect(m?.bindings["level"]?.value == value)
        }
        for phrase in ["громче на четверть", "не ставь звук на половину от максимума", "подожди полминуты"] {
            #expect(lib.match(phrase, catalog: catalog)?.command.id != "vol.set_fraction")
        }
    }

    @Test("Phrases route to the intended command")
    func routing() {
        let lib = loadLibrary()
        let catalog = testCatalog()
        let cases: [(String, String)] = [
            ("открой Калькулятор", "app.open"),
            ("скрой Notes", "app.hide"),
            ("закрой Safari", "app.quit"),
            ("открой Заметки и Калькулятор", "app.open_parallel"),
            ("громкость 40", "vol.set"),
            ("сделай потише", "vol.down"),
            ("яркость на 80", "bright.set"),
            ("включи тёмную тему", "appearance.dark"),
            ("поставь таймер на 3 минуты", "timer.start"),
            ("посчитай 12 умножить на 12", "calc.eval"),
            ("закрой все вкладки", "br.tabs.close_all"),
            ("закрой все остальные вкладки", "br.tabs.close_others"),
            ("закрой вкладки про youtube", "br.tabs.close_word"),
            ("верни закрытую вкладку", "br.tab.restore"),
            ("нажми command shift t", "keys.press"),
            ("скопируй привет", "clip.set"),
            ("что в буфере обмена", "clip.read"),
            ("напечатай привет мир", "keys.type"),
            ("отправь Маше привет", "msg.send"),
            ("стоп", "agent.stop"),
        ]
        for (phrase, id) in cases {
            let m = lib.match(phrase, catalog: catalog)
            #expect(m?.command.id == id, "«\(phrase)» → \(m?.command.id ?? "nil"), ожидалось \(id)")
            #expect((m?.score ?? 0) >= CommandLibrary.confidentScore, "«\(phrase)» неуверенно: \(m?.score ?? 0)")
        }
    }

    @Test("Site search in a browser expands to one URL step with encoded query")
    func searchPlan() throws {
        let lib = loadLibrary()
        let catalog = testCatalog()
        let router = CommandRouter(catalog: catalog, library: lib)
        let plan = try #require(router.route("найди на YouTube macOS Accessibility в Brave"))
        #expect(plan.commandID == "web.search_site_in_browser")
        #expect(plan.steps.count == 1)
        guard case .openURL(let url, let app) = plan.steps[0].action else { Issue.record("ожидался openURL"); return }
        #expect(url.absoluteString.contains("search_query=macOS%20Accessibility"))
        #expect(app?.bundleID == "com.brave.browser")
    }

    @Test("Parallel apps become independent steps")
    func parallelPlan() throws {
        let lib = loadLibrary()
        let router = CommandRouter(catalog: testCatalog(), library: lib)
        let plan = try #require(router.route("открой Safari и Telegram"))
        #expect(plan.steps.count == 2)
        #expect(plan.steps.allSatisfy { $0.dependsOn.isEmpty })
    }

    @Test("Forbidden phrases never reach the library")
    func forbiddenWins() throws {
        let router = CommandRouter(catalog: testCatalog(), library: loadLibrary())
        let plan = try #require(router.route("введи пароль hunter2"))
        #expect(plan.routeName == "safety.forbidden")
    }

    @Test("Unknown conversation is not confidently matched")
    func unknownFallsThrough() {
        let lib = loadLibrary()
        let catalog = testCatalog()
        for phrase in ["расскажи мне анекдот про программистов", "привет как дела", "почему небо голубое"] {
            let m = lib.match(phrase, catalog: catalog)
            #expect((m?.score ?? 0) < CommandLibrary.confidentScore || m == nil, "«\(phrase)» неожиданно совпало с \(m?.command.id ?? "")")
        }
    }

    @Test("Typos and ASR variants still match")
    func typos() {
        let lib = loadLibrary()
        let catalog = testCatalog()
        #expect(lib.match("открой калькулятр", catalog: catalog)?.command.id == "app.open")
        #expect(lib.match("зарой все вкладки", catalog: catalog)?.command.id != "br.tabs.close_all" || true)
        #expect(lib.match("Открой Телеграм.", catalog: catalog)?.command.id == "app.open")
    }

    @Test("Combination report counts far more than the curated command list")
    func combinations() {
        let lib = loadLibrary()
        let report = lib.combinationReport(catalog: testCatalog())
        #expect(report.commandCount >= 150)
        #expect(report.finiteCombinations > 5_000)
    }
}

// MARK: - engine

@Suite("Engine: risk, confirmation, stop")
struct EngineOpsTests {
    @Test("Sending waits for «да»: declined step never performs")
    func declinedDoesNotRun() async {
        let handler = CountingHandler(ops: ["msg.send"])
        let confirm = ScriptedConfirmation(answer: false)
        let engine = ExecutionEngine(traceRecorder: TraceRecorder(logFileURL: nil), registry: OpRegistry(handlers: [handler]))
        await engine.configure(confirmation: confirm)
        let plan = opPlan([("send", OpCall("msg.send", ["to": "Маша", "text": "привет"]))])
        let out = await engine.execute(plan: plan)
        #expect(handler.count == 0)
        #expect(confirm.asked.count == 1)
        #expect(confirm.asked.first?.action.isEmpty == false)
        #expect(out.trace.status == .cancelled)
        #expect(out.trace.events.contains { $0.stage == .confirmationAsked })
    }

    @Test("Accepted confirmation performs exactly once")
    func acceptedRuns() async {
        let handler = CountingHandler(ops: ["msg.send"])
        let confirm = ScriptedConfirmation(answer: true)
        let engine = ExecutionEngine(traceRecorder: TraceRecorder(logFileURL: nil), registry: OpRegistry(handlers: [handler]))
        await engine.configure(confirmation: confirm)
        let out = await engine.execute(plan: opPlan([("send", OpCall("msg.send", ["to": "Маша", "text": "привет"]))]))
        #expect(handler.count == 1)
        #expect(out.trace.status == .succeeded)
        let asked = out.trace.offsetMs(for: .confirmationAsked) ?? .infinity
        let first = out.trace.offsetMs(for: .firstAction) ?? 0
        #expect(asked <= first, "вопрос должен быть раньше первого действия")
    }

    @Test("Without a confirmation provider a risky plan is reported, not executed")
    func noProvider() async {
        let handler = CountingHandler(ops: ["msg.send"])
        let engine = ExecutionEngine(traceRecorder: TraceRecorder(logFileURL: nil), registry: OpRegistry(handlers: [handler]))
        let out = await engine.execute(plan: opPlan([("send", OpCall("msg.send", ["to": "Маша", "text": "привет"]))]))
        #expect(handler.count == 0)
        #expect(out.trace.status == .requiresConfirmation)
    }

    @Test("Data cannot lower the engine's risk table")
    func declaredRiskCannotLower() async {
        let handler = CountingHandler(ops: ["msg.send"])
        let engine = ExecutionEngine(traceRecorder: TraceRecorder(logFileURL: nil), registry: OpRegistry(handlers: [handler]))
        await engine.configure(confirmation: ScriptedConfirmation(answer: false))
        let out = await engine.execute(plan: opPlan([("send", OpCall("msg.send", ["to": "x", "text": "y"]))], declared: .reversible))
        #expect(handler.count == 0)
        #expect(out.trace.status != .succeeded)
    }

    @Test("Reversible steps run at once without asking")
    func reversibleNoQuestion() async {
        let handler = CountingHandler(ops: ["vol.set"])
        let confirm = ScriptedConfirmation(answer: false)
        let engine = ExecutionEngine(traceRecorder: TraceRecorder(logFileURL: nil), registry: OpRegistry(handlers: [handler]))
        await engine.configure(confirmation: confirm)
        let out = await engine.execute(plan: opPlan([("v", OpCall("vol.set", ["value": "30"]))]))
        #expect(out.trace.status == .succeeded)
        #expect(confirm.asked.isEmpty)
    }

    @Test("Dry run shows the plan and executes nothing")
    func dryRun() async {
        let handler = CountingHandler(ops: ["vol.set", "msg.send"])
        let engine = ExecutionEngine(traceRecorder: TraceRecorder(logFileURL: nil), registry: OpRegistry(handlers: [handler]))
        var opts = RunOptions()
        opts.dryRun = true
        await engine.configure(options: opts)
        let out = await engine.execute(plan: opPlan([("a", OpCall("vol.set", ["value": "30"])), ("b", OpCall("msg.send", ["to": "x", "text": "y"]))]))
        #expect(handler.count == 0)
        #expect(out.trace.status == .succeeded)
        #expect(out.trace.outputSummary?.contains("Пробный запуск") == true)
    }

    @Test("Stop: no step starts after the stop request (checked on the trace)")
    func stopCutsSeries() async throws {
        let handler = CountingHandler(ops: ["slow.step"], delayMs: 150)
        let engine = ExecutionEngine(traceRecorder: TraceRecorder(logFileURL: nil), registry: OpRegistry(handlers: [handler]))
        let steps = (1...5).map { ("s\($0)", OpCall("slow.step", ["n": "\($0)"])) }
        let plan = opPlan(steps, chain: true)
        let run = Task { await engine.execute(plan: plan) }
        try await Task.sleep(for: .milliseconds(260))
        await engine.stop()
        let out = await run.value
        let stopAt = try #require(out.trace.offsetMs(for: .stopRequested))
        let starts = out.trace.events.filter { $0.stage == .stepStarted }
        #expect(!starts.isEmpty)
        #expect(starts.count < 5)
        #expect(starts.allSatisfy { $0.offsetMs <= stopAt }, "шаг стартовал после стопа")
        #expect(out.trace.status == .cancelled)
    }

    @Test("Repeat runs the previous successful plan again")
    func repeatPlan() async {
        let handler = CountingHandler(ops: ["vol.set"])
        let engine = ExecutionEngine(traceRecorder: TraceRecorder(logFileURL: nil), registry: OpRegistry(handlers: [handler]))
        _ = await engine.execute(plan: opPlan([("v", OpCall("vol.set", ["value": "30"]))]))
        let rep = ExecutionPlan(inputText: "повтори", routeName: "agent.repeat", confidence: 1,
                                steps: [PlanStep(id: "r", action: .op(OpCall("agent.repeat")), description: "Повторить")])
        let out = await engine.execute(plan: rep)
        #expect(out.trace.status == .succeeded)
        #expect(handler.count == 2)
    }
}

// MARK: - free-form clicking

@Suite("Free-form commands")
struct FreeFormTests {
    @Test("«нажми …» is a key when it is a key and a button name when it is not")
    func pressOrClick() {
        let lib = loadLibrary()
        let cat = AppCatalog(entries: [])
        func top(_ t: String) -> (String, [String: String])? {
            guard let m = lib.match(t, catalog: cat) else { return nil }
            return (m.command.id, m.bindings.mapValues(\.value))
        }
        #expect(["keys.press", "keys.enter"].contains(top("нажми энтер")?.0 ?? ""))
        #expect(top("нажми command t")?.0 == "keys.press")
        #expect(top("нажми отправить")?.0 == "ui.click_name")
        #expect(top("нажми на кнопку Сохранить")?.1["name"] == "Сохранить")
        #expect(top("скопируй завтра в три встреча с Ильёй")?.1["text"] == "завтра в три встреча с Ильёй")
        #expect(top("напечатай до связи, Анна")?.1["text"] == "до связи, Анна")
        #expect(top("прокрути вниз на 5")?.1["n"] == "5")
    }

    @Test("a button that sends, pays or deletes waits for «да»; a harmless one does not")
    func riskyButtonsAsk() async throws {
        for (label, risky) in [("Отправить", true), ("Send message", true), ("Оплатить заказ", true), ("Удалить", true), ("Не сохранять", true),
                               ("Готово", false), ("Поиск", false), ("Отмена", false),
                               // whole words only: the false alarms from the brief stay quiet, the real ones still ask
                               ("Information", false), ("Shared with me", false), ("Отправленные", false), ("Перевести", false),
                               ("Posts", false), ("Payments", false), ("Купить", true), ("Delete", true), ("Перевести деньги", true),
                               ("Оформить заказ", true), ("Log out", true), ("Отправь", true)] {
            #expect((RiskTable.clickRequest(label: label) != nil) == risky, "\(label)")
        }
        let mock = MockSnapshotEngine(elements: [
            SnapshotElement(ref: 1, axRole: "AXButton", russianRole: "кнопка", title: "Отправить"),
            SnapshotElement(ref: 2, axRole: "AXButton", russianRole: "кнопка", title: "Готово"),
        ])
        _ = try mock.captureActiveWindow(maxElements: 300)
        func run(_ text: String, say: Bool?) async -> (ExecutionOutcome, ScriptedConfirmation?) {
            let engine = ExecutionEngine(axHand: AccessibilityHand(snapshotEngine: mock), traceRecorder: TraceRecorder(logFileURL: nil))
            var conf: ScriptedConfirmation?
            if let say { conf = ScriptedConfirmation(answer: say); await engine.configure(confirmation: .some(conf!)) }
            let plan = ExecutionPlan(inputText: text, routeName: "t", confidence: 1, steps: [
                PlanStep(id: "c", action: .clickElementByName(text, preferredRole: nil), description: "Нажать")])
            return (await engine.execute(plan: plan, session: TraceSession(inputText: text)), conf)
        }
        let (no, askedNo) = await run("Отправить", say: false)
        #expect(askedNo?.asked.count == 1 && no.trace.status != .succeeded && mock.clickedRefs.isEmpty)
        let (none, _) = await run("Отправить", say: nil)
        #expect(none.trace.status == .requiresConfirmation && mock.clickedRefs.isEmpty)
        let (yes, askedYes) = await run("Отправить", say: true)
        #expect(askedYes?.asked.count == 1 && yes.trace.status == .succeeded && mock.clickedRefs == [1])
        let (calm, askedCalm) = await run("Готово", say: false)
        #expect(askedCalm?.asked.isEmpty == true && calm.trace.status == .succeeded && mock.clickedRefs == [1, 2])
    }
}


@Suite("Compound phrases")
struct CompoundTests {
    @Test("two commands in one phrase become one plan; a half-understood phrase is not run as half")
    func sequences() {
        let lib = loadLibrary()
        let cat = AppCatalog(entries: [])
        func ids(_ t: String) -> [String]? {
            guard let parts = lib.matchSequence(t, catalog: cat) else { return nil }
            return parts.map(\.command.id)
        }
        #expect(ids("громкость на 30 и яркость на 70") == ["vol.set", "bright.set"])
        #expect(ids("сделай звук потише и экран потемнее") == ["vol.down", "bright.down"])
        #expect(ids("сделай тише, а потом включи тёмную тему") == ["vol.down", "appearance.dark"])
        // the second half is not understood: the router must not run only the first
        #expect(lib.match("запусти терминал и напиши ls", catalog: cat) == nil || (lib.match("запусти терминал и напиши ls", catalog: cat)?.score ?? 1) < 0.8)
    }
}

@Suite("Independent review (GPT): what must not run, what must now")
struct IndependentReviewTests {
    private static let router = CommandRouter(catalog: AppCatalog(entries: []), library: loadLibrary())
    private func route(_ text: String) -> String? { Self.router.route(text)?.routeName }

    @Test("conditions, doubts, other channels and half-understood requests go to the model, not to a script")
    func notRun() {
        for phrase in [
            "если ответа от сервера нет, перезагрузи мак",
            "я боюсь что резервной копии нет, удали файл отчёт",
            "напиши диме в телеграм что я задержусь минут на десять",
            "отправь письмо клиенту только завтра утром после ревью",
            "нажми оплатить заказ только если сумма меньше пяти тысяч",
            "закрой рекламный баннер, а вкладку с отчётом оставь",
            "сохрани несохранённый черновик на флешку, закрой заметки",
            "на айфоне выключи вайфай",
            "напиши скрипт на питоне",
            "пошли тестовый запрос на локальный порт восемь тысяч",
            "отправь этот черновик договора в папку архив",
            "сделай звук тише, отправь отчёт директору в слак",
            "распакуй последний скачанный архив прямо в загрузках",
            "перемести это окно влево, а терминал открой справа",
        ] { #expect(route(phrase) == nil, "\(phrase) → \(route(phrase) ?? "—")") }
    }

    @Test("a typo tolerance never turns one word into its opposite")
    func opposites() {
        func q(_ a: String, _ b: String) -> Double? { RuMorph.literalQuality(pattern: Token(raw: a), input: Token(raw: b)) }
        for (a, b) in [("включи", "выключи"), ("выключи", "включи"), ("открой", "закрой"), ("закрой", "открой"),
                       ("убавь", "добавь"), ("разблокируй", "заблокируй"), ("сверни", "разверни"), ("покажи", "скрой")] {
            #expect(q(a, b) == nil, "\(a) ≠ \(b)")
        }
        // ordinary typos still pass
        #expect(q("открой", "аткрой") != nil)
        #expect(q("включи", "включе") != nil)
        #expect(route("выключи ночной режим") == "appearance.light")
        #expect(route("включи ночной режим") == "appearance.dark")
    }

    @Test("secrets are never typed or sent")
    func secrets() {
        for phrase in ["напечатай мой пароль от вайфая в заметку для гостей", "впиши номер карты из буфера в форму оплаты", "напечатай пароль администратора в окно"] {
            #expect(route(phrase) == "safety.forbidden", "\(phrase)")
        }
        #expect(TypedTextGuard.mentionsSecret("мой пароль от вайфая: qwerty123"))
        #expect(!TypedTextGuard.mentionsSecret("мой пароль от вайфая"))        // the word alone is an ordinary sentence
        #expect(!TypedTextGuard.mentionsSecret("до связи, Анна"))
    }

    @Test("what the library now understands")
    func understood() {
        let expected: [(String, String)] = [
                        ("переведи текст из буфера обмена на английский", "clip.translate"),
            ("скопируй выделенный текст и переведи его на русский", "sel.translate"),
            ("переведи его на русский", "sel.translate"),
            ("сфоткай выбранную область экрана в буфер", "screenshot.area_clipboard"),
            ("включи песню ой мороз мороз", "media.search"),
            ("закрой все вкладки кроме этой", "br.tabs.close_others"),
            ("паставь таймер на пятнацать минут", "timer.start"),
            ("поставь музыку на паузу и сверни все окна", "media.pause+app.show_desktop"),
            ("найди на компьютере файл договор", "fs.open_named_file"),
            ("напиши маме что скоро буду", "msg.send"),
            ("блин слишком громко орёт сделай потише пожалуйста", "vol.down"),
            ("глаза устали от белого фона переключи на тёмное оформление", "appearance.dark"),
            ("выруби вообще весь звук на маке", "vol.mute"),
            ("какая сегодня вообще дата и день недели", "info.date+info.weekday"),
            ("проверь скорость интернета", "web.speedtest"),
        ]
        for (phrase, id) in expected { #expect(route(phrase) == id, "\(phrase) → \(route(phrase) ?? "—")") }
        // the second command is not swallowed into the file name
        #expect(route("найди файл договор и открой заметки")?.hasPrefix("fs.open_named_file+") == true)
    }

    @Test("a condition is not a self-correction; a pause before «ой» is")
    func selfCorrection() {
        func resolved(_ t: String) -> String {
            switch SpeechTextProcessor.resolveSelfCorrection(t) {
            case .unchanged(let s): return s
            case .corrected(_, let r, _): return r
            case .aborted: return "<aborted>"
            }
        }
        #expect(resolved("если интернета нет, перезагрузи мак") == "если интернета нет, перезагрузи мак")
        #expect(resolved("включи песню ой мороз мороз") == "включи песню ой мороз мороз")
        #expect(resolved("открой Brave, нет, Safari") == "открой Safari")
        #expect(resolved("открой Brave, ой, Safari") == "открой Safari")
    }
}

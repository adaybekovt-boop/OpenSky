import Foundation
import Testing
@testable import SkyDriveCore

// MARK: - Test helpers

private final class StubWeatherFetcher: WeatherFetching, @unchecked Sendable {
    private let lock = NSLock()
    private var _cities: [String] = []
    var requestedCities: [String] { lock.withLock { _cities } }
    let provider: @Sendable (String) -> WeatherForecast

    init(_ provider: @escaping @Sendable (String) -> WeatherForecast) {
        self.provider = provider
    }

    func fetch(city: String) async throws -> WeatherForecast {
        lock.withLock { _cities.append(city) }
        return provider(city)
    }
}

private func sampleForecast(city: String = "Алматы", eveningRain: Bool = true, eveningTemp: Double = 6) -> WeatherForecast {
    var hours: [WeatherForecast.HourPoint] = []
    for h in 0..<24 {
        let rain = eveningRain && h >= 16 && h <= 20
        let t: Double = h >= 18 ? eveningTemp : (h >= 12 ? 16 : 11)
        hours.append(.init(
            dayOffset: 0, hour: h, tempC: t, feelsLikeC: t - 2,
            precipProb: rain ? 75 : 5, precipMm: rain ? 1.8 : 0, windMs: h >= 18 ? 7 : 3, code: rain ? 61 : 1
        ))
    }
    for h in 0..<24 {
        hours.append(.init(
            dayOffset: 1, hour: h, tempC: city == "Алматы" ? 23 : 20, feelsLikeC: city == "Алматы" ? 22 : 19,
            precipProb: 0, precipMm: 0, windMs: 2, code: 0
        ))
    }
    let days = [
        WeatherForecast.DayPoint(dayOffset: 0, minC: eveningTemp, maxC: 18, precipProbMax: eveningRain ? 75 : 10, precipMmSum: eveningRain ? 4.2 : 0, windMaxMs: 7, code: eveningRain ? 61 : 1),
        WeatherForecast.DayPoint(dayOffset: 1, minC: 12, maxC: city == "Алматы" ? 23 : 26, precipProbMax: 0, precipMmSum: 0, windMaxMs: 3, code: 0),
        WeatherForecast.DayPoint(dayOffset: 2, minC: 14, maxC: 25, precipProbMax: 10, precipMmSum: 0, windMaxMs: 4, code: 1),
    ]
    return WeatherForecast(city: city, currentTempC: 16, currentFeelsLikeC: 14, currentWindMs: 3, currentCode: 1, hours: hours, days: days)
}

private func naturalCatalog() -> AppCatalog {
    func app(_ id: String, _ en: String, _ ru: String, _ aliases: [String]) -> AppEntry {
        AppEntry(bundleID: id, englishName: en, localizedName: ru, aliases: aliases,
                 appURL: URL(fileURLWithPath: "/Applications/\(en).app"), urlSchemes: [], hasScriptingDictionary: false)
    }
    return AppCatalog(entries: [
        app("ru.keepcoder.Telegram", "Telegram", "Telegram", ["Telegram", "Телеграм", "Телега"]),
        app("com.apple.dt.Xcode", "Xcode", "Xcode", ["Xcode", "Икскод"]),
        app("com.apple.Terminal", "Terminal", "Терминал", ["Terminal", "Терминал"]),
        app("com.apple.Notes", "Notes", "Заметки", ["Notes", "Заметки"]),
        app("com.apple.ActivityMonitor", "Activity Monitor", "Мониторинг системы", ["Activity Monitor", "Мониторинг системы"]),
    ])
}

private func tempDir() -> URL {
    FileManager.default.temporaryDirectory.appendingPathComponent("skynt-test-\(UUID().uuidString)", isDirectory: true)
}

private func call(_ id: String, _ name: String, _ json: String) -> ModelEvent {
    .toolCall(ToolCall(id: id, name: name, input: JSONValue.parse(json)!))
}

// MARK: - Suites

@Suite("Natural agency: intent separation, live answers, context & everyday speech")
struct NaturalAgencyTests {

    // MARK: P0 — Intent classification & no browser-dumping

    @Test("P0: «Какая погода?» vs «Открой погоду» vs «Мне брать зонт?» resolve to distinct intents and actions")
    func weatherIntentSeparation() throws {
        let lib = CommandLibrary.load(includeUser: false, knownOps: OpRegistry.allKnownOps)
        #expect(lib.issues.isEmpty, "\(lib.issues)")
        let router = CommandRouter(catalog: naturalCatalog(), library: lib, policy: RoutingPolicy(simpleOnly: true))

        // 1. Question → live weather.get (NOT Google Search!)
        let q = try #require(router.route("Какая сегодня погода?"))
        #expect(IntentClassifier.classify("Какая сегодня погода?") == .answer)
        if case .op(let c)? = q.steps.first?.action {
            #expect(c.name == "weather.get" && c.args["focus"] == "summary")
        } else { Issue.record("expected weather.get, got \(q.steps)") }

        // 2. Explicit open action → weather.open
        let open = try #require(router.route("Открой погоду"))
        #expect(IntentClassifier.classify("Открой погоду") == .directAction)
        if case .op(let c)? = open.steps.first?.action {
            #expect(c.name == "weather.open")
        } else { Issue.record("expected weather.open, got \(open.steps)") }

        // 3. Advice question → weather.get with umbrella focus (NOT Google Search!)
        let umbrella = try #require(router.route("Мне брать зонт?"))
        #expect(IntentClassifier.classify("Мне брать зонт?") == .advice)
        if case .op(let c)? = umbrella.steps.first?.action {
            #expect(c.name == "weather.get" && c.args["focus"] == "umbrella")
        } else { Issue.record("expected weather.get(umbrella), got \(umbrella.steps)") }

        // 4. Cold & evening rain questions → live weather.get with exact focus & part
        let cold = try #require(router.route("На улице холодно?"))
        if case .op(let c)? = cold.steps.first?.action {
            #expect(c.name == "weather.get" && c.args["focus"] == "cold")
        } else { Issue.record("expected weather.get(cold)") }

        let eveningRain = try #require(router.route("Вечером дождь будет?"))
        if case .op(let c)? = eveningRain.steps.first?.action {
            #expect(c.name == "weather.get" && c.args["focus"] == "rain" && c.args["part"] == "evening")
        } else { Issue.record("expected weather.get(rain, evening)") }

        let eveningCold = try #require(router.route("Мне холодно будет вечером?"))
        if case .op(let c)? = eveningCold.steps.first?.action {
            #expect(c.name == "weather.get" && c.args["focus"] == "cold" && c.args["part"] == "evening")
        } else { Issue.record("expected weather.get(cold, evening)") }
    }

    @Test("P0: audit table — every everyday local request works directly without dumping to Google")
    func auditTableCoverage() throws {
        let lib = CommandLibrary.load(includeUser: false, knownOps: OpRegistry.allKnownOps)
        let router = CommandRouter(catalog: naturalCatalog(), library: lib, policy: RoutingPolicy(simpleOnly: false))

        let expectations: [(String, String)] = [
            ("Какая сегодня погода?", "weather.get"),
            ("Мне брать зонт?", "weather.get"),
            ("На улице холодно?", "weather.get"),
            ("Вечером дождь будет?", "weather.get"),
            ("Мне холодно будет вечером?", "weather.get"),
            ("Слишком громко", "vol.change"),
            ("Блин, слишком громко", "vol.change"),
            ("Я ничего не слышу", "vol.change"),
            ("Сделай потише", "vol.change"),
            ("Чёт темновато", "bright.change"),
            ("Сколько зарядки осталось?", "info.get"),
            ("Что у меня сегодня по планам?", "schedule.read"),
            ("Сколько у меня свободного времени сегодня?", "schedule.read"),
            ("Через двадцать минут напомни выключить духовку", "reminders.add"),
            ("Что тут написано?", "screen.ocr"),
            ("Что за херня тут написана?", "screen.ocr"),
            ("Я закончил на сегодня", "profile.wrap_up"),
            ("Давай поработаем", "profile.work_mode"),
            ("Что-то мак тормозит", "sys.diagnose"),
            ("Что я пропустил?", "sys.notifications"),
            ("Найди тот документ, который я вчера делал", "fs.recent"),
            ("А где мой файл?", "fs.recent"),
        ]

        for (phrase, expectedOp) in expectations {
            let plan = try #require(router.route(phrase), "«\(phrase)» was not matched")
            guard case .op(let call)? = plan.steps.first?.action else {
                Issue.record("«\(phrase)» matched non-op step: \(plan.steps)")
                continue
            }
            #expect(call.name == expectedOp, "«\(phrase)» → \(call.name), expected \(expectedOp)")
        }

        // «Мне нужен телеграм» opens Telegram directly
        let tg = try #require(router.route("Мне нужен телеграм"))
        if case .openApp(let app)? = tg.steps.first?.action {
            #expect(app.bundleID == "ru.keepcoder.Telegram")
        } else { Issue.record("expected Telegram openApp") }
    }

    @Test("P0: with a model configured, questions/advice/screen/ambiguous phrases go to the model instead of Google")
    func modelTakesQuestionsAndAdvice() {
        let lib = CommandLibrary.load(includeUser: false, knownOps: OpRegistry.allKnownOps)
        let router = CommandRouter(catalog: naturalCatalog(), library: lib, policy: RoutingPolicy(simpleOnly: true))

        // Plain commands stay instant local even when a model is enabled:
        for instant in [
            "Сделай потише", "Блин, слишком громко", "Чёт темновато", "Я ничего не слышу",
            "Мне нужен телеграм", "Сколько зарядки осталось?", "Через двадцать минут напомни выключить духовку",
            "Открой погоду", "Загугли Swift concurrency", "Какая сегодня погода?", "Мне брать зонт?",
            "Что у меня сегодня по планам?", "Что-то мак тормозит",
        ] {
            #expect(router.route(instant) != nil, "«\(instant)» should stay fast local")
        }

        // Questions that would otherwise only dump Google, or need screen/model reasoning, go to the model:
        for modelTask in [
            "Что такое квантовая запутанность?",
            "Я хочу что-нибудь посмотреть",
            "Что тут написано?",
            "Что за херня тут написана?",
            "Можешь глянуть, что там?",
            "А переведи это",
            "Мне это больше не нужно",
            "Сделай как вчера",
            "Не, я про другое",
            "Я закончил на сегодня",
            "Мне через час выходить",
        ] {
            #expect(router.route(modelTask) == nil, "«\(modelTask)» should go to the model, got \(router.route(modelTask)?.routeName ?? "nil")")
        }
    }

    // MARK: P0 — Live weather analyzer & WeatherOps

    @Test("Weather analyzer gives direct human Russian answers for summary, umbrella, evening rain, cold, and tomorrow")
    func weatherAnalyzerResponses() {
        let f = sampleForecast(city: "Алматы", eveningRain: true, eveningTemp: 6)

        let today = WeatherAnalyzer.answer(f, query: .init(day: "today", part: "now", focus: "summary", currentHour: 13))
        #expect(today.contains("Алматы") && today.contains("+16°") && today.contains("дождь") && today.contains("зонт"))

        let umbrella = WeatherAnalyzer.answer(f, query: .init(day: "today", part: "all", focus: "umbrella", currentHour: 13))
        #expect(umbrella.contains("дождь") && umbrella.contains("зонт"))

        let eveningCold = WeatherAnalyzer.answer(f, query: .init(day: "today", part: "evening", focus: "cold", currentHour: 13))
        #expect(eveningCold.contains("+6°") && eveningCold.contains("ветер") && (eveningCold.contains("куртк") || eveningCold.contains("пальто")))

        let tomorrow = WeatherAnalyzer.answer(f, query: .init(day: "tomorrow", part: "all", focus: "summary", currentHour: 13))
        #expect(tomorrow.contains("Завтра") && tomorrow.contains("Алматы") && tomorrow.contains("+23°") && tomorrow.contains("без осадков"))

        let dry = sampleForecast(city: "Алматы", eveningRain: false, eveningTemp: 21)
        let dryUmbrella = WeatherAnalyzer.answer(dry, query: .init(day: "today", part: "all", focus: "umbrella", currentHour: 13))
        #expect(dryUmbrella.contains("без осадков") && dryUmbrella.contains("не нужен"))
    }

    // MARK: P1 — Continuous multi-turn conversation context

    @Test("P1: continuous dialogue «Какая сегодня погода?» → «А завтра?» → «А в Москве?» → «Тогда напомни утром взять очки»")
    func continuousWeatherDialogue() async throws {
        let dir = tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let profileStore = UserProfileStore(root: dir)
        try profileStore.save(UserProfile(homeCity: "Алматы"))

        let fetcher = StubWeatherFetcher { city in sampleForecast(city: city) }
        let weatherHandler = WeatherOps(fetcher: fetcher, profileStore: profileStore)
        let lib = CommandLibrary.load(includeUser: false, knownOps: OpRegistry.allKnownOps)
        let writes = CountingHandler(ops: ["reminders.add"])
        let registry = OpRegistry(handlers: [weatherHandler, LocalOps(), writes])
        let runtime = SkyDriveRuntime(
            catalog: naturalCatalog(), store: nil, traceRecorder: TraceRecorder(logFileURL: nil),
            library: lib, registry: registry
        )
        let stub = StubProvider(turns: [
            .init(events: [call("r", "reply", #"{"text":"Во сколько утром напомнить?"}"#), .finished(.endTurn, ModelUsage())]),
        ])
        runtime.useModel(provider: stub, speed: .fast)
        runtime.modelAgent?.profileStore = profileStore

        // Turn 1: «Какая сегодня погода?» → live answer using profile city (Алматы), no model call
        let t1 = await runtime.run(command: "Какая сегодня погода?")
        #expect(t1.trace.status == .succeeded)
        #expect(t1.trace.modelCalls == 0)
        #expect(t1.reply?.contains("Алматы") == true)
        #expect(runtime.engine.conversation.latestTopic() == .weather(city: "Алматы", dayOffset: 0))

        // Turn 2: «А завтра?» → resolved immediately against active weather topic!
        let t2 = await runtime.run(command: "А завтра?")
        #expect(t2.trace.status == .succeeded)
        #expect(t2.trace.modelCalls == 0)
        #expect(t2.reply?.contains("Завтра") == true && t2.reply?.contains("Алматы") == true)
        #expect(runtime.engine.conversation.latestTopic() == .weather(city: "Алматы", dayOffset: 1))

        // Turn 3: «А в Москве?» → keeps tomorrow + switches city to Москва!
        let t3 = await runtime.run(command: "А в Москве?")
        #expect(t3.trace.status == .succeeded)
        #expect(t3.trace.modelCalls == 0)
        #expect(t3.reply?.contains("Москва") == true && t3.reply?.contains("Завтра") == true)
        #expect(runtime.engine.conversation.latestTopic() == .weather(city: "Москва", dayOffset: 1))

        // Preserve the check that a model question sees weather, the profile and the date.
        _ = await runtime.run(command: "Как думаешь, что мне надеть?")
        let promptSent = try #require(stub.requests.first?.messages.first?.blocks.first)
        if case .text(let body) = promptSent {
            #expect(body.contains("<recent_conversation"))
            #expect(body.contains("active_topic=\"weather(city=Москва, day=завтра)\""))
            #expect(body.contains("<user_profile>") && body.contains("home_city: Алматы"))
            #expect(body.contains("<context time="))
        } else { Issue.record("missing text block") }

        // Return to the forecast, then finish the whole reminder without any more model calls.
        _ = await runtime.run(command: "Какая погода завтра в Москве?")
        let t4 = await runtime.run(command: "Тогда напомни утром взять очки")
        #expect(t4.trace.status == .succeeded)
        #expect(t4.trace.modelCalls == 0)
        #expect(t4.reply == "Во сколько утром напомнить?")
        #expect(writes.count == 0)
        let t5 = await runtime.run(command: "В9.")
        #expect(t5.trace.status == .succeeded)
        #expect(t5.trace.modelCalls == 0)
        #expect(writes.performed == [OpCall("reminders.add", ["text":"взять очки","day":"tomorrow","hour":"9","minute":"0"])])
        #expect(!fetcher.requestedCities.contains("девять"))
    }

    // MARK: P0 — Closed-loop Goal Verification in ModelAgent

    @Test("P0: ModelAgent verifies goal fulfillment and does not stop after an action when user asked a question/advice")
    func goalVerificationContinuesUntilReply() async throws {
        let handler = CountingHandler(ops: ["test.open"])
        let catalog = naturalCatalog()
        let lib = CommandLibrary(commands: [
            CommandDef(id: "t.open", category: "test", title: "Open", phrases: ["тест"], steps: [StepDef(op: "test.open")]),
        ], tables: .empty, knownOps: nil)
        let engine = ExecutionEngine(traceRecorder: TraceRecorder(logFileURL: nil), catalog: catalog, tables: lib.tables, registry: OpRegistry(handlers: [handler]))
        let stub = StubProvider(turns: [
            // Turn 1: model runs a plain action without replying to a user question.
            .init(events: [call("a", "run_command", #"{"id":"t.open"}"#), .finished(.toolUse, ModelUsage())]),
            // Turn 2: goal verification nudge triggers; model verifies and answers.
            .init(events: [call("r", "reply", #"{"text":"Проверил: сегодня без дождя, куртка не нужна."}"#), .finished(.endTurn, ModelUsage())]),
        ])
        let agent = ModelAgent(provider: stub, engine: engine, catalog: catalog, library: lib, speed: .fast)
        let outcome = await agent.run(text: "Как думаешь, мне сегодня брать куртку?")
        #expect(outcome.trace.status == .succeeded)
        #expect(stub.requests.count == 2)
        #expect(outcome.reply == "Проверил: сегодня без дождя, куртка не нужна.")
        let nudge = try #require(stub.requests[1].messages.last)
        #expect(nudge.blocks.contains { if case .text(let t) = $0 { return t.contains("Goal check") } else { return false } })
    }

    @Test("ModelAgent maps all 5 new native tools (get_weather, read_schedule, system_diagnostics, check_notifications, remember_preference)")
    func newToolMapping() {
        let mapper = ToolMapper(catalog: naturalCatalog(), library: CommandLibrary(commands: [], tables: .empty, knownOps: nil), inputText: "x", memory: ConversationMemory())
        func op(_ name: String, _ json: String) -> OpCall? {
            let m = mapper.map(ToolCall(id: "t", name: name, input: JSONValue.parse(json)!))
            if case .op(let c)? = m.steps.first?.action { return c }
            return nil
        }
        #expect(op("get_weather", #"{"city":"Алматы","day":"tomorrow","focus":"umbrella"}"#) == OpCall("weather.get", ["city": "Алматы", "day": "tomorrow", "part": "now", "focus": "umbrella"]))
        #expect(op("read_schedule", #"{"day":"today","mode":"free"}"#) == OpCall("schedule.read", ["day": "today", "mode": "free"]))
        #expect(op("system_diagnostics", "{}") == OpCall("sys.diagnose"))
        #expect(op("check_notifications", "{}") == OpCall("sys.notifications"))
        #expect(op("remember_preference", #"{"key":"city","value":"Алматы"}"#) == OpCall("profile.set", ["key": "city", "value": "Алматы"]))
        for name in ["get_weather", "read_schedule", "system_diagnostics", "check_notifications"] {
            #expect(ModelTools.needsResult(ToolCall(id: "1", name: name, input: .object([:]))))
        }
    }

    // MARK: Schedule, Diagnostics, Notifications & UserProfile unit tests

    @Test("ScheduleAnalyzer summarizes plans and computes exact free-time windows")
    func scheduleAnalysis() throws {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(secondsFromGMT: 5 * 3600)!
        func at(_ h: Int, _ m: Int) -> Date {
            cal.date(from: DateComponents(year: 2026, month: 12, day: 21, hour: h, minute: m))!
        }
        let events = [
            ScheduleEvent(title: "Стендап", start: at(10, 0), end: at(11, 0)),
            ScheduleEvent(title: "Встреча с дизайнером", start: at(14, 0), end: at(16, 0)),
        ]
        let reminders = [ScheduleReminder(title: "Купить кофе")]

        let summary = ScheduleAnalyzer.summarize(events: events, reminders: reminders, day: "today", mode: "all", now: at(9, 0), calendar: cal)
        #expect(summary.contains("2 события") && summary.contains("Стендап") && summary.contains("Встреча с дизайнером") && summary.contains("Купить кофе"))

        let free = ScheduleAnalyzer.freeTimeSummary(events: events, day: "today", now: at(11, 0), calendar: cal, dayStartHour: 9, dayEndHour: 21)
        #expect(free.contains("8 ч") && free.contains("11:00–14:00") && free.contains("16:00–21:00"))
    }

    @Test("DiagnosticsAnalyzer groups browser helpers and explains CPU/RAM bottlenecks in plain Russian")
    func diagnosticsAnalysis() {
        let ps = """
         48.2  8.5 /Applications/Brave Browser.app/Contents/MacOS/Brave Browser
         39.5  7.2 /Applications/Brave Browser.app/Contents/Frameworks/Brave Browser Helper (Renderer)
         12.0  4.0 /Applications/Xcode.app/Contents/MacOS/Xcode
        """
        let procs = DiagnosticsAnalyzer.parseProcesses(ps)
        #expect(procs.first?.name == "Brave Browser")
        #expect((procs.first?.cpuPercent ?? 0) > 85)

        let snap = SystemDiagnosticsSnapshot(
            load1m: 6.4, cpuCores: 8, ramUsedGB: 14.5, ramTotalGB: 16,
            diskFreeGB: 120, thermalState: .serious, topProcesses: procs
        )
        let explanation = DiagnosticsAnalyzer.explain(snap)
        #expect(explanation.contains("Brave Browser") && explanation.contains("Память почти забита") && explanation.contains("нагрет"))
    }

    @Test("NotificationsAnalyzer summarizes Dock badges and active timers")
    func notificationsAnalysis() {
        let text = NotificationsAnalyzer.summarize(
            badges: [AppBadge(appName: "Telegram", badge: "5"), AppBadge(appName: "Почта", badge: "2")],
            timers: ["Духовка — осталось 12 мин"],
            axTrusted: true
        )
        #expect(text.contains("Telegram (5)") && text.contains("Почта (2)") && text.contains("Духовка"))
    }

    @Test("P2: UserProfile persists opt-in preferences, renders compact block, and respects disable switch")
    func userProfileLifecycle() throws {
        let dir = tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = UserProfileStore(root: dir)

        var p = store.load()
        _ = p.apply(key: "city", value: "Алматы")
        _ = p.apply(key: "work_apps", value: "Xcode, Terminal, Telegram")
        _ = p.apply(key: "watch", value: "научпоп и технологии")
        _ = p.apply(key: "reply_style", value: "кратко")
        try store.save(p)

        let reloaded = UserProfileStore(root: dir).load()
        #expect(reloaded.homeCity == "Алматы")
        #expect(reloaded.workApps == ["Xcode", "Terminal", "Telegram"])
        #expect(reloaded.replyStyle == .brief)

        let rendered = try #require(reloaded.renderForModel())
        #expect(rendered.contains("home_city: Алматы") && rendered.contains("work_apps: Xcode, Terminal, Telegram") && rendered.contains("watch_preference: научпоп"))

        // Opt-out hides profile completely from model
        var disabled = reloaded
        disabled.enabled = false
        #expect(disabled.renderForModel() == nil)
    }

    @Test("PlanMemory never caches live-data ops like weather, schedule, diagnostics, or notifications")
    func liveOpsNeverCached() {
        for op in ["weather.get", "schedule.read", "sys.diagnose", "sys.notifications", "fs.recent", "screen.ocr"] {
            #expect(PlanMemory.unkeepableOps.contains(op), "\(op) should not be cached in PlanMemory")
        }
    }
}

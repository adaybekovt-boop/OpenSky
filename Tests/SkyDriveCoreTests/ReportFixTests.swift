import Foundation
import Testing
@testable import SkyDriveCore

/// Does what it is told, except `test.fail`, which always fails.
final class FlakyHandler: OperationHandler, @unchecked Sendable {
    let ops = ["test.ok", "test.fail"]
    func tier(of op: OpCall) -> HandTier { .urlAndWorkspace }
    func perform(_ op: OpCall, context: ExecContext) async throws -> HandActionResult {
        context.markFirst()
        if op.name == "test.fail" { throw HandError.actionFailed("не вышло") }
        return HandActionResult(tier: .urlAndWorkspace, summary: "ok")
    }
}

@Suite("Fixes from the audit report")
struct ReportFixTests {
    @Test("two steps with one id never stop the process")
    func repeatedStepIds() async {
        let handler = CountingHandler(ops: ["test.a"])
        let engine = ExecutionEngine(traceRecorder: TraceRecorder(logFileURL: nil), registry: OpRegistry(handlers: [handler]))
        let plan = ExecutionPlan(inputText: "a", routeName: "test", confidence: 1, steps: [
            PlanStep(id: "s", action: .op(OpCall("test.a")), description: "a"),
            PlanStep(id: "s", action: .op(OpCall("test.a")), description: "a again"),
        ])
        let out = await engine.execute(plan: plan)
        #expect(out.trace.status == .succeeded || out.trace.status == .failed)       // an answer, not a crash
    }

    @Test("a plan with a repeated id is not kept in memory")
    func repeatedIdsNotKept() {
        let a = PlanStep(id: "s", action: .op(OpCall("vol.set", ["value": "10"])), description: "a")
        let plan = ExecutionPlan(inputText: "x", routeName: "model", confidence: 1, steps: [a, a], source: .model)
        #expect(PlanMemory.encode(plan) == nil)
    }

    @Test("an absurd length of time is refused, not a trap")
    func hugeDuration() {
        func entry(_ id: String, _ en: String, _ ru: String) -> AppEntry {
            AppEntry(bundleID: id, englishName: en, localizedName: ru, aliases: [en, ru], appURL: URL(fileURLWithPath: "/Applications/\(en).app"), urlSchemes: [], hasScriptingDictionary: false)
        }
        let library = CommandLibrary.load(includeUser: false, knownOps: OpRegistry.allKnownOps)
        let router = CommandRouter(catalog: AppCatalog(entries: [entry("com.apple.Notes", "Notes", "Заметки")]), library: library)
        for phrase in ["таймер на 99999999999999999 часов", "таймер на 9223372036854775807 минут", "поставь таймер на 100000000000 часов 5 минут"] {
            _ = router.route(phrase)
        }
    }

    @Test("an undo that fails halfway keeps what is left, and the part that worked is not done twice")
    func undoKeepsTheRest() async {
        let engine = ExecutionEngine(traceRecorder: TraceRecorder(logFileURL: nil), registry: OpRegistry(handlers: [FlakyHandler()]))
        engine.undo.record(title: "три шага", steps: [UndoRecord(title: "три шага", inverse: [OpCall("test.ok"), OpCall("test.fail"), OpCall("test.ok")])])
        let outcome = await engine.undoLast()
        #expect(outcome?.trace.status == .failed)
        let left = engine.undo.latest
        #expect(left?.inverse.map(\.name) == ["test.fail", "test.ok"])      // the first step is done and gone
        #expect(left?.title == "три шага")
    }

    @Test("a finished undo leaves nothing behind")
    func undoFinished() async {
        let engine = ExecutionEngine(traceRecorder: TraceRecorder(logFileURL: nil), registry: OpRegistry(handlers: [FlakyHandler()]))
        engine.undo.record(title: "один шаг", steps: [UndoRecord(title: "один шаг", inverse: [OpCall("test.ok")])])
        let outcome = await engine.undoLast()
        #expect(outcome?.trace.status == .succeeded)
        #expect(engine.undo.latest == nil)
    }

    @Test("an entry put back keeps its id, its age and its place on top")
    func restoreKeepsIdentity() {
        let center = UndoCenter()
        center.record(title: "A", steps: [UndoRecord(title: "A", inverse: [OpCall("test.ok")])])
        center.record(title: "B", steps: [UndoRecord(title: "B", inverse: [OpCall("test.ok")])])
        guard let top = center.pop() else { Issue.record("empty"); return }
        center.restore(top)
        #expect(center.latest?.id == top.id && center.latest?.title == "B" && center.count == 2)
    }

    @Test("a routine runs through the real library and router, and every operation in it is one the engine knows")
    func routineThroughLibrary() {
        let routine = UserRoutine(id: "t1", phrase: "режим работы", steps: [
            RoutineStep(kind: .dnd, value: "on"), RoutineStep(kind: .volume, value: "20"),
            RoutineStep(kind: .openApp, value: "com.apple.dt.Xcode", label: "Открыть Xcode"),
        ])
        let file = RoutineCompiler.compile([routine])
        let library = CommandLibrary(commands: file.commands, tables: .empty, knownOps: OpRegistry.allKnownOps)
        #expect(library.issues.isEmpty, "\(library.issues)")
        let xcode = AppEntry(bundleID: "com.apple.dt.Xcode", englishName: "Xcode", localizedName: "Xcode", aliases: ["Xcode"],
                             appURL: URL(fileURLWithPath: "/Applications/Xcode.app"), urlSchemes: [], hasScriptingDictionary: false)
        let router = CommandRouter(catalog: AppCatalog(entries: [xcode]), library: library)
        for phrase in ["режим работы", "включи режим работы", "запусти сценарий режим работы"] {
            let plan = router.route(phrase)
            #expect(plan?.commandID == "user.routine.t1", "phrase: \(phrase)")
            #expect(plan?.steps.count == 3, "phrase: \(phrase)")
        }
    }

    @Test("a pinned plan stays when the memory is trimmed, comes first, and keeps its pin when remembered again")
    func pinnedPlans() async throws {
        let store = try SQLiteStore(path: ":memory:")
        for i in 0..<4 { try await store.rememberPlan(phrase: "фраза номер \(i)", route: "model", payload: "{}") }
        try await store.setPlanPinned(phrase: "фраза номер 0", pinned: true)
        try await store.trimPlans(keep: 2)
        let left = try await store.listPlans()
        #expect(left.count == 2)
        #expect(left.first?.phrase == "фраза номер 0" && left.first?.pinned == true)
        try await store.rememberPlan(phrase: "фраза номер 0", route: "model", payload: "{\"x\":1}")
        let again = try await store.listPlans()
        #expect(again.first { $0.phrase == "фраза номер 0" }?.pinned == true)
    }

    @Test("a plan answers to other words; a plan under those words is replaced; a phrase that points at the talk is refused")
    func renamedPlans() async throws {
        let store = try SQLiteStore(path: ":memory:")
        let memory = PlanMemory(store: store)
        try await store.rememberPlan(phrase: "старая фраза", route: "model", payload: "{\"a\":1}")
        try await store.rememberPlan(phrase: "новая фраза", route: "model", payload: "{\"b\":2}")
        let renamed = await memory.rename(phrase: "старая фраза", to: "  Новая, пожалуйста, ФРАЗА!  ")
        #expect(renamed == "новая фраза")
        let rows = try await store.listPlans()
        #expect(rows.count == 1 && rows.first?.payload == "{\"a\":1}")
        let tooShort = await memory.rename(phrase: "новая фраза", to: "слово")
        let pointing = await memory.rename(phrase: "новая фраза", to: "вставь его")
        let missing = await memory.rename(phrase: "нет такой", to: "другая фраза")
        #expect(tooShort == nil && pointing == nil && missing == nil)
    }

    @Test("a timer takes the words after its time as its label, and a plain timer stays plain")
    func labeledTimer() {
        let library = CommandLibrary.load(includeUser: false, knownOps: OpRegistry.allKnownOps)
        let router = CommandRouter(catalog: AppCatalog(entries: []), library: library)
        func op(_ phrase: String) -> (id: String?, call: OpCall?) {
            let plan = router.route(phrase)
            if case .op(let c)? = plan?.steps.first?.action { return (plan?.commandID, c) }
            return (plan?.commandID, nil)
        }
        let labeled = op("поставь таймер на 15 минут выключить духовку")
        #expect(labeled.id == "timer.start_labeled")
        #expect(labeled.call?.name == "timer.start" && labeled.call?.args["seconds"] == "900" && labeled.call?.args["label"] == "выключить духовку")
        let plain = op("поставь таймер на 15 минут")
        #expect(plain.id == "timer.start" && plain.call?.args["seconds"] == "900")
    }

    @Test("money is converted by the same phrases as metres; the rates themselves are not in the library")
    func currencyPhrases() {
        let library = CommandLibrary.load(includeUser: false, knownOps: OpRegistry.allKnownOps)
        let router = CommandRouter(catalog: AppCatalog(entries: []), library: library)
        func convert(_ phrase: String) -> (String?, String?, String?) {
            let plan = router.route(phrase)
            if case .op(let c)? = plan?.steps.first?.action, c.name == "convert.unit" { return (c.args["value"], c.args["from"], c.args["to"]) }
            return (nil, nil, nil)
        }
        #expect(convert("сколько будет 350 долларов в тенге") == ("350", "usd", "kzt"))
        #expect(convert("переведи 100 евро в рубли") == ("100", "eur", "rub"))
        #expect(convert("переведи 5 килограммов в фунты") == ("5", "kg", "lb"))
        let units = library.tables.units.filter { $0.kind == "currency" }
        #expect(units.count >= 20 && units.allSatisfy { $0.factor == 0 })
    }

    @Test("tabs unticked on the card stay open; exactly the ticked ones are closed")
    func untickedTabsStay() async throws {
        let bundle = "example.browser"
        let all = (1...6).map { i in TabInfo(windowID: "w", windowIndex: 1, tabID: "t\(i)", index: i, title: "Вкладка \(i)", url: "https://example.invalid/\(i)", active: i == 1) }
        let backend = TickBrowser(tabs: all)
        var opts = RunOptions()
        opts.chromiumBackend = backend
        let app = AppEntry(bundleID: bundle, englishName: "Example", localizedName: "Example", aliases: [],
                           appURL: URL(fileURLWithPath: "/fixture.app"), urlSchemes: [], hasScriptingDictionary: false)
        var ctx = ExecContext(catalog: AppCatalog(entries: [app]),
                              hands: HandSet(url: URLWorkspaceHand(), script: ScriptHand(), ax: AccessibilityHand()), options: opts)
        // Closing a window keeps its card with the tab list; closing tabs asks nothing and shows «Отменить».
        let op = OpCall("br.window.close", ["browser": bundle])
        let handler = ChromiumOps()
        guard case .confirm(let review) = try await handler.preflight(op, context: ctx) else { Issue.record("no list shown"); return }
        #expect(review.selectable && review.items.count == 6)
        guard let kept = review.removing([0, 3]) else { Issue.record("nothing left"); return }
        #expect(kept.items == ["Вкладка 2", "Вкладка 3", "Вкладка 5", "Вкладка 6"])
        ctx.confirmed = true
        ctx.reviewedTargets = kept.reviewedTargets
        _ = try await handler.perform(op, context: ctx)
        let closed = await backend.closed
        #expect(closed == ["t2", "t3", "t5", "t6"])
        // everything unticked: nothing is left to say «да» to
        #expect(review.removing(Set(0..<6)) == nil)
        #expect(review.removing([]) == review)
    }

    @Test("the «да» covers what is ticked at that moment, whichever channel it comes from")
    func brokerCarriesTheTicks() async {
        let broker = ConfirmationBroker(timeout: 5)
        let request = ConfirmationRequest(action: "Закрыть вкладки: 3", items: ["a", "b", "c"])
        async let decision = broker.decide(request)
        for _ in 0..<100 where broker.pending == nil { try? await Task.sleep(for: .milliseconds(10)) }
        broker.setUnticked([1])
        broker.answer(yes: true)
        let d = await decision
        #expect(d == ConfirmationDecision(approved: true, excluded: [1]))
        // the next question starts with nothing unticked, and a «нет» carries no ticks
        async let second = broker.decide(request)
        for _ in 0..<100 where broker.pending == nil { try? await Task.sleep(for: .milliseconds(10)) }
        broker.setUnticked([0, 2])
        broker.answer(yes: false)
        let secondDecision = await second
        #expect(secondDecision == ConfirmationDecision(approved: false, excluded: []))
    }
}


@Suite("Reply streamed from Anthropic")
struct AnthropicReplyStreamTests {
    @Test("the text of reply grows while its block is open, and the finished call is whole")
    func growing() throws {
        let d = AnthropicStreamDecoder(streamsReply: true)
        var shown = ""
        var calls: [ToolCall] = []
        let lines = [
            #"{"type":"content_block_start","index":0,"content_block":{"type":"tool_use","id":"t1","name":"reply","input":{}}}"#,
            #"{"type":"content_block_delta","index":0,"delta":{"type":"input_json_delta","partial_json":"{\"text\":\"При"}}"#,
            #"{"type":"content_block_delta","index":0,"delta":{"type":"input_json_delta","partial_json":"вет, "}}"#,
            #"{"type":"content_block_delta","index":0,"delta":{"type":"input_json_delta","partial_json":"мир\"}"}}"#,
            #"{"type":"content_block_stop","index":0}"#,
        ]
        for line in lines {
            for e in try d.feed(line) {
                if case .replyDelta(let t) = e { shown += t }
                if case .toolCall(let c) = e { calls.append(c) }
            }
        }
        #expect(shown == "Привет, мир")
        #expect(calls.count == 1 && calls[0].input.object?["text"]?.string == "Привет, мир")
        // other tools never stream, and without the switch nothing does
        let quiet = AnthropicStreamDecoder()
        _ = try quiet.feed(lines[0])
        #expect(try quiet.feed(lines[1]).isEmpty)
    }
}

@Suite("Second audit: what was confirmed in the code", .serialized)
struct SecondAuditTests {
    @Test("a stop that came before the question was put leaves no card and no wait")
    func cancelledFirst() async {
        let broker = ConfirmationBroker(timeout: 5)
        let request = ConfirmationRequest(action: "Отправить сообщение")
        let task = Task { () -> Bool in
            try? await Task.sleep(for: .milliseconds(200))        // returns at once: the task is already cancelled
            return await broker.confirm(request)
        }
        task.cancel()
        let started = Date()
        let answer = await task.value
        #expect(!answer)
        #expect(Date().timeIntervalSince(started) < 2, "the question waited for its timeout")
        #expect(broker.pending == nil)
        // and the next question is not held up by a ghost
        async let next = broker.confirm(request)
        for _ in 0..<100 where broker.pending == nil { try? await Task.sleep(for: .milliseconds(10)) }
        #expect(broker.pending != nil)
        broker.answer(yes: true)
        let nextAnswer = await next
        #expect(nextAnswer)
    }

    @Test("Finder's «Delete Immediately» asks first, however the keys are written")
    func deleteImmediately() {
        for combo in ["option+cmd+delete", "Cmd+Option+Backspace", "alt+cmd+delete"] {
            let call = OpCall("keys.press", ["combo": KeyComboAliases.canonical(combo: combo)])
            #expect(RiskTable.classify(call) == .requiresConfirmation, "combo: \(combo)")
        }
        #expect(RiskTable.classify(OpCall("keys.press", ["combo": "cmd+t"])) == .reversible)
    }

    @Test("a model-supplied link of another scheme is refused by the library; a web page is not")
    func linkFromModel() {
        let library = CommandLibrary.load(includeUser: false, knownOps: OpRegistry.allKnownOps)
        let catalog = AppCatalog(entries: [])
        func result(_ url: String) -> Bool {
            if case .plan = library.invoke(id: "web.open_url", args: ["url": url], inputText: "x", catalog: catalog) { return true }
            return false
        }
        #expect(result("https://apple.com"))
        #expect(result("apple.com"))
        #expect(!result("file:///etc/hosts"))
        #expect(!result("javascript:alert(1)"))
    }

    @Test("Sonnet is not told «thinking: disabled»; Haiku still is, and a forced tool goes with it")
    func anthropicParameters() {
        func body(_ model: String) -> [String: JSONValue] {
            let r = ModelRequest(system: "S", tools: [], messages: [.user("x")], speed: .fast)
            return AnthropicWire.body(r, model: model, stream: true, omitThinking: AnthropicWire.rejectsDisabledThinking(model)).object ?? [:]
        }
        let haiku = body("claude-haiku-5-5")
        #expect(haiku["thinking"]?.object?["type"]?.string == "disabled" && haiku["tool_choice"]?.object?["type"]?.string == "any")
        let sonnet = body("claude-sonnet-5-5")
        #expect(sonnet["thinking"] == nil && sonnet["tool_choice"]?.object?["type"]?.string == "auto")
        #expect(sonnet["output_config"]?.object?["effort"]?.string == "low")
    }
}

/// One actual control. A partial query must inherit the control’s risk.
private final class RiskWindow: WindowSnapshotEngine, @unchecked Sendable {
    let engineName = "RiskWindow"
    let label: String
    init(_ label: String) { self.label = label }
    private let lock = NSLock()
    private var _pressed: [String] = []
    var pressed: [String] { lock.withLock { _pressed } }
    private var snapshot: WindowSnapshot {
        WindowSnapshot(appName: "Магазин", bundleID: "test.shop", windowTitle: "Корзина",
                       elements: [SnapshotElement(ref: 1, axRole: "AXButton", russianRole: "кнопка", title: label)],
                       durationMs: 1, visitedNodeCount: 1, truncated: false, engineName: engineName)
    }
    func isAccessibilityTrusted() -> Bool { true }
    func captureActiveWindow(maxElements: Int) throws -> WindowSnapshot { snapshot }
    func captureApplication(pid: pid_t, appName: String, bundleID: String?, maxElements: Int) throws -> WindowSnapshot { snapshot }
    func click(ref: Int) throws -> ClickedElementInfo { lock.withLock { _pressed.append("ref\(ref)") }; return ClickedElementInfo(ref: ref, russianRole: "кнопка", title: label, actionUsed: "AXPress", durationMs: 1) }
    func clickByName(_ query: String, preferredRole: String?) throws -> ClickedElementInfo {
        lock.withLock { _pressed.append(query) }
        return ClickedElementInfo(ref: 1, russianRole: "кнопка", title: label, actionUsed: "AXPress", durationMs: 1)
    }
    func latestSnapshot() -> WindowSnapshot? { snapshot }
    func stageActiveWindow(maxElements: Int) throws -> StagedSnapshot { StagedSnapshot(snapshot: snapshot) }
    func adoptStaged(_ id: UUID) -> WindowSnapshot? { snapshot }
    func focus(ref: Int) throws -> ClickedElementInfo { try click(ref: ref) }
}

@Suite("Click by name: the pressed button is judged, not the words")
struct ClickByNameRiskTests {
    private func run(_ query: String, label: String, answer: Bool) async -> (ExecutionOutcome, RiskWindow, ScriptedConfirmation) {
        let window = RiskWindow(label)
        let yes = ScriptedConfirmation(answer: answer)
        let engine = ExecutionEngine(axHand: AccessibilityHand(snapshotEngine: window), traceRecorder: TraceRecorder(logFileURL: nil),
                                     registry: OpRegistry(handlers: []), confirmation: yes)
        await engine.useFixtureFront("test.shop", name: "Магазин")
        let plan = ExecutionPlan(inputText: "нажми " + query, routeName: "test", confidence: 1,
                                 steps: [PlanStep(id: "s", action: .clickElementByName(query, preferredRole: nil), description: "Нажимаю " + query)])
        return (await engine.execute(plan: plan), window, yes)
    }

    @Test("Покупка остаётся за человеком даже при подключённом подтверждении")
    func manualPurchase() async {
        for answer in [false, true] {
            let (out, window, confirmation) = await run("купи", label: "Купить", answer: answer)
            #expect(confirmation.asked.isEmpty && window.pressed.isEmpty)
            #expect(out.trace.status == .failed && out.trace.errorMessage?.contains("Покупки") == true)
        }
    }

    @Test("Сокращение «отпр» наследует риск кнопки и не подтверждает результат")
    func asksFirst() async {
        for answer in [false, true] {
            let (out, window, confirmation) = await run("отпр", label: "Отправить", answer: answer)
            #expect(confirmation.asked.count == 1 && confirmation.asked.first?.action.contains("Отправить") == true)
            #expect(window.pressed == (answer ? ["ref1"] : []))
            #expect(out.trace.status == (answer ? .failed : .cancelled) && out.reply == nil)
        }
    }
}

private actor TickBrowser: ChromiumBackend {
    nonisolated let name = "fixture"
    private var tabs: [TabInfo]
    var closed: [String] = []
    init(tabs: [TabInfo]) { self.tabs = tabs }
    func listTabs(bundleID: String) async throws -> [TabInfo] { tabs }
    func closeTabs(bundleID: String, tabs: [TabInfo]) async throws { closed += tabs.map(\.tabID) }
    func openTab(bundleID: String, url: String?, windowID: String?) async throws { throw HandError.unsupported("fixture") }
    func activate(bundleID: String, tab: TabInfo) async throws { throw HandError.unsupported("fixture") }
    func newWindow(bundleID: String, url: String?, incognito: Bool) async throws { throw HandError.unsupported("fixture") }
    func closeWindow(bundleID: String, windowID: String) async throws { throw HandError.unsupported("fixture") }
    func navigate(bundleID: String, tab: TabInfo, action: TabNavigation) async throws { throw HandError.unsupported("fixture") }
}

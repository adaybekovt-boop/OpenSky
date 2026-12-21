import Foundation
import Testing
@testable import SkyDriveCore

func astraTool(_ id: String, _ name: String, _ json: String) -> ModelEvent {
    .toolCall(ToolCall(id: id, name: name, input: JSONValue.parse(json)!))
}
let astraDone = ModelEvent.finished(.toolUse, ModelUsage())

final class AstraEvents: AgentEventSink, Sendable {
    let log = Guarded<[AgentEvent]>([])
    func emit(_ event: AgentEvent) { log.withLock { $0.append(event) } }
    var texts: [String] {
        log.withLock { events in events.compactMap {
            switch $0 {
            case .reply(let s), .replyStreaming(let s), .caption(let s), .sticker(let s, _): s
            default: nil
            }
        } }
    }
}

func astraRuntime(_ w: AstraWindow, _ provider: any ModelProvider, events: AstraEvents = AstraEvents(),
                  registry: OpRegistry = OpRegistry(handlers: [])) async -> SkyDriveRuntime {
    let rt = SkyDriveRuntime(catalog: astraApps(), store: nil, traceRecorder: TraceRecorder(logFileURL: nil),
                             snapshotEngine: w, library: astraLibrary, registry: registry)
    let hand = await rt.engine.urlHand
    hand.interceptor = { _ in true }
    await rt.engine.setFrontAppResolver { w.state.withLock { $0.front } }
    await rt.setDryRun(false, persist: false)
    await rt.setEvents(events)
    rt.useModel(provider: provider, speed: .fast, observesAfterActions: true)
    return rt
}

@Suite struct AstraExecutionTests {
    @Test func noStreamedOrFinalSuccessOnUnverifiedEffect() async throws {
        let w = AstraWindow()
        _ = try w.captureActiveWindow(maxElements: 120)
        let events = AstraEvents()
        let stub = StubProvider(turns: [.init(events: [
            .replyDelta("Готово"), astraTool("click", "click", #"{"ref":"@34"}"#),
            astraTool("answer", "reply", #"{"text":"Готово"}"#), astraDone])])
        let rt = await astraRuntime(w, stub, events: events)
        let model = try #require(rt.modelAgent)
        let out = await model.run(text: "Перейди дальше", snapshot: w.latestSnapshot()?.formattedText, events: events)
        #expect(out.trace.status == .failed)
        #expect(out.reply?.contains("Готово") != true)
        #expect(!events.texts.contains(where: { $0.contains("Готово") }))
        #expect(w.state.withLock { $0.clicks } == [34])
        #expect(stub.requests.count == 1)
    }

    @Test func aBatchCannotCarryAnOldRefThroughNavigation() async throws {
        let w = AstraWindow()
        w.state.withLock { s in
            s.rows.append(astraElement(32, "AXLink", "Открыть"))
            s.onClick = { s, _ in
                s.title = "Иное окно"
                s.rows = [astraElement(34, "AXButton", "Другая кнопка")]
            }
        }
        _ = try w.captureActiveWindow(maxElements: 120)
        let stub = StubProvider(turns: [.init(events: [
            astraTool("first", "click", #"{"ref":"@32"}"#),
            astraTool("second", "click", #"{"ref":"@34"}"#),
            astraTool("r", "reply", #"{"text":"Готово"}"#), astraDone])])
        let rt = await astraRuntime(w, stub)
        let model = try #require(rt.modelAgent)
        let out = await model.run(text: "Открой раздел и перейди дальше", snapshot: w.latestSnapshot()?.formattedText)
        #expect(out.trace.status != .succeeded)
        #expect(w.state.withLock { !$0.clicks.contains(34) })
        #expect(out.reply != "Готово")
    }

    @Test func neverBindOldWindowTextToTheCurrentRefTable() async throws {
        let w = AstraWindow()
        let old = try w.captureActiveWindow(maxElements: 120)
        w.state.withLock {
            $0.window = UUID()
            $0.rows = [astraElement(34, "AXButton", "Новый объект")]
        }
        _ = try w.captureActiveWindow(maxElements: 120)
        let stub = StubProvider(turns: [.init(events: [astraTool("press", "click", #"{"ref":"@34"}"#),
                                                       astraTool("r", "reply", #"{"text":"Готово"}"#), astraDone])])
        let rt = await astraRuntime(w, stub)
        let model = try #require(rt.modelAgent)
        let out = await model.run(text: "Перейди дальше", snapshot: old.formattedText)
        #expect(w.state.withLock { $0.clicks.isEmpty })
        #expect(out.trace.status == .failed && out.reply == nil && stub.requests.count == 1)
    }

    @Test func identicalWindowTextDoesNotRenewTheObservation() async throws {
        let w = AstraWindow()
        let stub = StubProvider(turns: [.init(events: [astraTool("press", "click", #"{"ref":"@34"}"#),
                                                       astraTool("r", "reply", #"{"text":"Готово"}"#), astraDone])])
        let rt = await astraRuntime(w, stub)
        let model = try #require(rt.modelAgent)
        let command = "Нажми на кнопку"
        let before = try #require(await rt.engine.modelWindow(for: command))
        w.state.withLock { $0.window = UUID() }
        let after = try w.captureActiveWindow(maxElements: 300)
        #expect(before.text == after.formattedText)
        let result = await model.run(text: command, window: before)
        #expect(w.state.withLock { $0.clicks.isEmpty } && result.trace.status == .failed && result.reply == nil)
    }

    @Test func onlyTheVerifiedFieldCanReceiveDependentInput() async throws {
        for named in [false, true] {
            for change in ["none", "otherField", "window", "afterFocus"] {
                let w = AstraWindow()
                w.state.withLock { s in
                    s.rows = [astraElement(7, "AXTextField", "Текст"), astraElement(8, "AXTextField", "Тема")]
                    s.onClick = { s, _ in
                        s.revision = UUID()
                        if change == "window" { s.window = UUID() }
                        s.rows = [astraElement(7, "AXTextField", "Текст", change == "otherField" ? [] : ["фокус"]),
                                  astraElement(8, "AXTextField", "Тема", change == "otherField" ? ["фокус"] : [])]
                        if change == "afterFocus" {
                            let first = s.reads + 1
                            s.onRead = { if $0.reads > first { $0.revision = UUID() } }
                        }
                    }
                }
                let old = try w.captureActiveWindow(maxElements: 120)
                let tools = named ? [astraTool("p", "focus_and_paste", #"{"field":"Текст","text":"черновик"}"#)] :
                    [astraTool("c", "click", #"{"ref":"@7"}"#), astraTool("t", "type_text", #"{"text":"черновик"}"#)]
                let stub = StubProvider(turns: [.init(events: tools + [
                    astraTool("r", "reply", #"{"text":"Готово"}"#), astraDone])])
                let writes = CountingHandler(ops: ["keys.type", "text.paste"])
                let rt = await astraRuntime(w, stub, registry: OpRegistry(handlers: [writes]))
                let model = try #require(rt.modelAgent)
                let out = await model.run(text: "Внеси черновик в поле Текст", snapshot: old.formattedText)
                #expect(w.state.withLock { $0.clicks } == [7])
                #expect(writes.count == (change == "none" ? 1 : 0))
                #expect((out.trace.status == .succeeded) == (change == "none"))
                if change != "none" { #expect(out.reply == nil) }
            }
        }
    }

    @Test func namingTheAppCannotDiscardTheOriginalWindowOrAnActivation() async throws {
        struct TakeFocus: AgentEventSink {
            let w: AstraWindow
            let changeProcess: Bool
            func emit(_ event: AgentEvent) {
                if case .stepFinished(0, true, _) = event {
                    w.state.withLock { s in
                        if changeProcess { s.pid += 1 }
                        s.window = UUID()
                    }
                }
            }
        }
        for change in ["before", "process", "window", "none"] {
            let w = AstraWindow()
            w.state.withLock { $0.rows = [astraElement(7, "AXTextField", "Текст", ["фокус"])] }
            let old = try w.captureActiveWindow(maxElements: 120)
            let app = change == "before" ? "Brave" : "Notes"
            let stub = StubProvider(turns: [.init(events: [
                astraTool("p", "focus_and_paste", #"{"app":"\#(app)","text":"черновик"}"#),
                astraTool("r", "reply", #"{"text":"Готово"}"#), astraDone], delaysMs: [80, 0, 0])])
            let writes = CountingHandler(ops: ["text.paste"])
            let rt = await astraRuntime(w, stub, registry: OpRegistry(handlers: [writes]))
            if change == "process" || change == "window" {
                await rt.setEvents(TakeFocus(w: w, changeProcess: change == "process"))
            }
            let hand = await rt.engine.urlHand
            hand.interceptor = { _ in
                w.state.withLock { s in
                    s.pid = 900
                    s.bundle = "com.apple.Notes"
                    s.app = "Notes"
                    s.window = UUID()
                }
                return true
            }
            let model = try #require(rt.modelAgent)
            let task = Task { await model.run(text: "Вставь черновик", snapshot: old.formattedText) }
            try #require(await astraEventually { !stub.requests.isEmpty })
            if change == "before" { w.state.withLock { $0.window = UUID() } }
            let out = await task.value
            #expect(writes.count == (change == "none" ? 1 : 0), "\(change)")
            #expect((out.trace.status == .succeeded) == (change == "none"), "\(change)")
            if change != "none" { #expect(out.reply == nil) }
        }
    }

    @Test func focusStolenWhileTheProviderIsThinking() async throws {
        for tool in [astraTool("t", "type_text", #"{"text":"черновик"}"#),
                     astraTool("p", "paste_text", #"{"text":"черновик"}"#),
                     astraTool("k", "press_keys", #"{"combo":"cmd+a"}"#),
                     astraTool("c", "click_element", #"{"query":"Дальше"}"#)] {
            let w = AstraWindow()
            let old = try w.captureActiveWindow(maxElements: 120)
            let stub = StubProvider(turns: [.init(events: [tool, astraTool("r", "reply", #"{"text":"Готово"}"#),
                                                           astraDone], delaysMs: [85, 0, 0])])
            let writes = CountingHandler(ops: ["keys.type", "text.paste", "keys.press"])
            let rt = await astraRuntime(w, stub, registry: OpRegistry(handlers: [writes]))
            let model = try #require(rt.modelAgent)
            let task = Task { await model.run(text: "Выполни действие здесь", snapshot: old.formattedText) }
            try #require(await astraEventually { !stub.requests.isEmpty })
            // Same app, title, roles, labels and numbers. Only the actual
            // window changed. There has been no new scan by the agent.
            w.state.withLock { $0.window = UUID() }
            let out = await task.value
            #expect(writes.count == 0 && w.state.withLock { $0.clicks.isEmpty })
            #expect(out.trace.status == .failed && out.reply == nil && stub.requests.count == 1)
        }
    }

    @Test func expandedShortcutInvalidatesTheRestOfARefBatch() async throws {
        let w = AstraWindow()
        let old = try w.captureActiveWindow(maxElements: 120)
        let stub = StubProvider(turns: [.init(events: [
            astraTool("first", "run_command", #"{"id":"keys.press","args":{"combo":"cmd+t"}}"#),
            astraTool("second", "click", #"{"ref":"@34"}"#), astraDone])])
        let keys = CountingHandler(ops: ["keys.press"])
        let rt = await astraRuntime(w, stub, registry: OpRegistry(handlers: [keys]))
        let agent = try #require(rt.modelAgent)
        let out = await agent.run(text: "Открой вкладку и перейди дальше", snapshot: old.formattedText)
        #expect(out.trace.status == .failed && out.reply == nil)
        #expect(w.state.withLock { $0.clicks.isEmpty })
    }

    @Test func anExpandedShortcutCanBeFollowedByAFreshRead() async throws {
        let w = AstraWindow()
        w.state.withLock { s in
            s.onClick = { live, ref in
                live.rows = [astraElement(ref, "AXButton", "Дальше", ["выбрана"])]
                live.revision = UUID()
            }
        }
        let old = try w.captureActiveWindow(maxElements: 120)
        let stub = StubProvider(turns: [
            .init(events: [astraTool("first", "run_command", #"{"id":"keys.press","args":{"combo":"cmd+t"}}"#), astraDone]),
            .init(events: [astraTool("second", "click", #"{"ref":"@34"}"#), astraDone]),
            .init(events: [astraTool("r", "reply", #"{"text":"Выбран раздел"}"#), astraDone])
        ])
        let keys = CountingHandler(ops: ["keys.press"])
        let rt = await astraRuntime(w, stub, registry: OpRegistry(handlers: [keys]))
        let agent = try #require(rt.modelAgent)
        let out = await agent.run(text: "Открой вкладку и перейди дальше", snapshot: old.formattedText)
        #expect(out.trace.status == .succeeded && out.reply == "Выбран раздел")
        #expect(keys.performed.map { $0["combo"] } == ["cmd+t"] && stub.requests.count == 3)
        #expect(w.state.withLock { $0.clicks } == [34])
    }

    @Test func aBatchCannotCarryANamedClickThroughNavigation() async throws {
        let w = AstraWindow()
        w.state.withLock { s in
            s.rows.append(astraElement(32, "AXLink", "Раздел"))
            s.onClick = { live, ref in
                if ref == 32 { live.window = UUID(); live.revision = UUID() }
            }
        }
        let old = try w.captureActiveWindow(maxElements: 120)
        let stub = StubProvider(turns: [.init(events: [astraTool("first", "click", #"{"ref":"@32"}"#),
            astraTool("second", "click_element", #"{"query":"Дальше"}"#),
            astraTool("r", "reply", #"{"text":"Готово"}"#), astraDone])])
        let rt = await astraRuntime(w, stub)
        let model = try #require(rt.modelAgent)
        let out = await model.run(text: "Выбери раздел и нажми дальше", snapshot: old.formattedText)
        #expect(out.trace.status == .failed && out.reply == nil)
        #expect(w.state.withLock { !$0.clicks.contains(34) })
    }

    @Test func cancellationAndEmptyStreamsNeverSucceed() async {
        for cancel in [false, true] {
            let w = AstraWindow()
            let e = await w.engine()
            let (steps, finish) = AsyncThrowingStream<PlanStep, Error>.makeStream()
            if cancel { finish.finish(throwing: CancellationError()) } else { finish.finish() }
            let out = await e.executeStreaming(text: "x", session: TraceSession(inputText: "x"), steps: steps) { _, _ in }
            #expect(out.trace.status == (cancel ? .cancelled : .failed))
        }
    }

    @Test func stopOrNewRequestSupersedesStream() async {
        for command in ["Стоп", "Открой Brave"] {
            let events = AstraEvents()
            let stub = StubProvider(turns: [.init(events: [
                .replyDelta("Поздний"), astraTool("r", "reply", #"{"text":"Поздний"}"#), astraDone
            ], delaysMs: [160, 0, 0])])
            let w = AstraWindow()
            let rt = await astraRuntime(w, stub, events: events)
            let task = Task { await rt.run(command: "Сочини сказку о луне") }
            #expect(await astraEventually { !stub.requests.isEmpty })
            let second = await rt.run(command: command)
            let first = await task.value
            #expect(first.trace.status == .cancelled)
            #expect(first.reply == nil)
            #expect(!events.texts.contains("Поздний"))
            #expect(stub.requests.count == 1)
            if command == "Стоп" { #expect(second.trace.status == .cancelled) }
        }
    }

    @Test func failedLocalWriteIsNeverRepeatedByModel() async {
        let w = AstraWindow()
        let tabs = AstraTabs(.extraBlank)
        let stub = StubProvider(turns: [.init(events: [astraTool("r", "reply", #"{"text":"Готово"}"#), astraDone])])
        let rt = await astraRuntime(w, stub, registry: OpRegistry(handlers: [ChromiumOps()]))
        var options = RunOptions()
        options.chromiumBackend = tabs
        options.browserScope = BrowserScope(browser: "com.brave.Browser")
        await rt.engine.setOptions(options)
        let out = await rt.run(command: "Так, открой новую вкладку YouTube")
        #expect(out.trace.status == .failed)
        #expect(stub.requests.isEmpty)
        #expect(await tabs.opens.count == 1)
        #expect(out.reply != "Готово")
    }
}

private struct AstraDelayedPermission: OperationHandler {
    let ops = ["fixture.permission"]
    let waiting = Guarded(false)
    let invocations = Guarded(0)
    func tier(of op: OpCall) -> HandTier { .accessibility }
    func preflight(_ op: OpCall, context: ExecContext) async throws -> OpPreflight {
        waiting.withLock { $0 = true }
        // A system reply can arrive even when the caller has cancelled.
        try? await Task.sleep(for: .milliseconds(500))
        return .proceed
    }
    func perform(_ op: OpCall, context: ExecContext) async throws -> HandActionResult {
        invocations.withLock { $0 += 1 }
        return HandActionResult(tier: .accessibility, summary: "Поздний результат")
    }
}

extension AstraExecutionTests {
    @Test func stopDuringPermissionOrConsent() async throws {
        let w = AstraWindow()
        let permission = AstraDelayedPermission()
        let events = AstraEvents()
        let rt = await astraRuntime(w, StubProvider(turns: []), events: events, registry: OpRegistry(handlers: [permission]))
        let plan = ExecutionPlan(inputText: "x", routeName: "fixture", confidence: 1,
            steps: [PlanStep(id: "p", action: .op(OpCall("fixture.permission")), description: "Проверка доступа")])
        let first = Task { await rt.engine.execute(plan: plan) }
        #expect(await astraEventually { permission.waiting.withLock { $0 } })
        await rt.stop()
        #expect(await first.value.trace.status == .cancelled)
        #expect(permission.invocations.withLock { $0 } == 0)
        let paired: [String] = events.log.withLock { all in all.compactMap { event in
            switch event {
            case .stepStarted: "start"
            case .stepFinished(_, let ok, _): ok ? "success" : "cancel"
            case .stopped: "stop"
            default: nil
            }
        } }
        #expect(paired == ["start", "cancel", "stop"])
        w.state.withLock { $0.rows = [astraElement(34, "AXButton", "Удалить")] }
        _ = try w.captureActiveWindow(maxElements: 120)
        let removal = ExecutionPlan(inputText: "Нажми @34", routeName: "fixture", confidence: 1,
            steps: [PlanStep(action: .clickElementRef(34), description: "Кнопка")])
        let second = Task { await rt.engine.execute(plan: removal) }
        #expect(await astraEventually { rt.broker.pendingID != nil })
        let id = try #require(rt.broker.pendingID)
        await rt.stop()
        #expect(await second.value.trace.status == .cancelled)
        // Late speech is consumed rather than forwarded as a new command.
        #expect(rt.broker.handleSpoken("Да", spoken: true, for: id))
        #expect(rt.broker.pendingID == nil)
        #expect(w.state.withLock { $0.clicks.isEmpty })
    }

    @Test func screenAnswerStreamsOnceAndNeverActs() async throws {
        let w = AstraWindow()
        let events = AstraEvents()
        let stub = StubProvider(turns: [.init(events: [.replyDelta("Текст"), .replyDelta(" окна"),
            astraTool("r", "reply", #"{"text":"Текст окна"}"#), .finished(.endTurn, ModelUsage())])])
        let rt = await astraRuntime(w, stub, events: events)
        let agent = try #require(rt.modelAgent)
        let out = await agent.run(text: "Что здесь написано?", snapshot: "Данные окна", events: events, screenQuestion: true)
        #expect(out.trace.status == .succeeded)
        #expect(out.reply == "Текст окна")
        #expect(stub.requests.count == 1)
        #expect(events.log.withLock { $0.contains(.replyStreaming("Текст")) })
        #expect(w.state.withLock { $0.reads == 0 && $0.clicks.isEmpty })
    }

    @Test func stopDuringConfiguredFallback() async {
        let primary = StubProvider(turns: [.init(events: [], failure: .http(status: 503, message: "fixture"))])
        let backup = StubProvider(turns: [.init(events: [astraTool("c", "click_element", #"{"query":"Дальше"}"#), astraDone],
                                                  delaysMs: [400, 0])])
        let pair = FallbackProvider(primary: primary, secondary: backup)
        let w = AstraWindow()
        let rt = await astraRuntime(w, pair)
        let running = Task { await rt.run(command: "Сочини сказку о луне") }
        #expect(await astraEventually { !backup.requests.isEmpty })
        await rt.stop()
        #expect(await running.value.trace.status == .cancelled)
        #expect(primary.requests.count == 1 && backup.requests.count == 1)
        #expect(w.state.withLock { $0.clicks.isEmpty })
    }
}

extension AstraExecutionTests {
    @Test func narrationOrObservationAloneCannotCompleteAnAction() async throws {
        let reply = astraTool("reply", "reply", #"{"text":"Готово"}"#)
        let snapshot = astraTool("read", "window_snapshot", "{}")
        let end = ModelEvent.finished(.endTurn, ModelUsage())
        for (command, turns) in [
            ("Перейди дальше", [[ModelEvent.textDelta("Готово"), end]]),
            ("Кликни по заголовку", [[.replyDelta("Готово"), reply, end]]),
            ("Нажми «Дальше»", [[snapshot, astraDone], [reply, end]]),
            ("Закрой это окно", [[snapshot, reply, astraDone]]),
            ("Открой Brave и выбери второй пункт", [[astraTool("front", "open_app", #"{"app":"Brave"}"#), reply, astraDone]])
        ] {
            let w = AstraWindow()
            let events = AstraEvents()
            let stub = StubProvider(turns: turns.map { .init(events: $0) })
            let rt = await astraRuntime(w, stub, events: events)
            let model = try #require(rt.modelAgent)
            let out = await model.run(text: command, events: events)
            #expect(out.trace.status == .failed && out.reply == nil, "\(command)")
            #expect(out.stepResults.allSatisfy { $0.reply != "Готово" })
            #expect(!events.texts.contains { $0.contains("Готово") })
            #expect(stub.requests.count == turns.count)
            #expect(w.state.withLock { $0.clicks.isEmpty })
        }
    }

    @Test func deniedSnapshotStopsBeforeAnotherProviderTurn() async throws {
        let w = AstraWindow()
        w.state.withLock { $0.permission = false }
        let stub = StubProvider(turns: [
            .init(events: [astraTool("look", "window_snapshot", "{}"), astraDone]),
            .init(events: [astraTool("r", "reply", #"{"text":"Готово"}"#), astraDone])
        ])
        let rt = await astraRuntime(w, stub)
        let agent = try #require(rt.modelAgent)
        let out = await agent.run(text: "Нажми «Дальше»")
        #expect(out.trace.status == .failed && out.reply == nil)
        #expect(stub.requests.count == 1 && w.state.withLock { $0.clicks.isEmpty })
    }

    @Test func compositionAndAdviceAreStillAnswers() async throws {
        for phrase in ["Привет", "Сочини рассказ", "Напиши тёплое поздравление", "Объясни, как закрыть вкладку"] {
            let stub = StubProvider(turns: [.init(events: [.textDelta("Вот текст"), .finished(.endTurn, .init())])])
            let rt = await astraRuntime(AstraWindow(), stub)
            let model = try #require(rt.modelAgent)
            let out = await model.run(text: phrase)
            #expect(out.trace.status == .succeeded && out.reply == "Вот текст")
            #expect(stub.requests.count == 1 && out.trace.offsetMs(for: .visibleResult) == nil)
        }
    }

    @Test func aModelCannotUpgradeItsOwnSpeed() throws {
        let mapper = ToolMapper(catalog: astraApps(), library: astraLibrary, inputText: "Прочти текст страницы")
        for id in ["agent.mode_fast", "agent.mode_accurate"] {
            let json = try #require(JSONValue.parse(#"{"id":"\#(id)"}"#))
            let mapped = mapper.map(ToolCall(id: "conf", name: "run_command", input: json))
            #expect(mapped.error != nil && mapped.steps.isEmpty)
        }
    }
}

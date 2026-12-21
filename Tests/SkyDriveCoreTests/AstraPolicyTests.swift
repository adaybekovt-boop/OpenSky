import Foundation
import Testing
@testable import SkyDriveCore

extension AstraWindow: InputTargetProviding {
    func inputTarget() throws -> InputTarget {
        try state.withLock { s in
            guard s.permission else { throw HandError.accessibilityPermissionDenied }
            let focus = s.rows.first { $0.states.contains("фокус") }
            let pid = s.pid, window = s.window, title = s.title, revision = s.revision
            return InputTarget(window: title, label: focus?.title ?? "", role: focus?.axRole ?? "",
                               secure: focus?.axRole == "AXSecureTextField") { [state] in
                state.withLock {
                    $0.permission && $0.pid == pid && $0.window == window && $0.title == title &&
                    $0.revision == revision && $0.rows.first(where: { $0.states.contains("фокус") }) == focus
                }
            }
        }
    }
}

@Suite struct AstraPolicyTests {
    private func execute(_ call: OpCall, in w: AstraWindow = AstraWindow(), approve: Bool = false,
                         switchWindow: Bool = false) async -> (ExecutionOutcome, [ConfirmationRequest], Int) {
        let handler = CountingHandler(ops: [call.name])
        let asks = Guarded<[ConfirmationRequest]>([])
        let rt = await astraRuntime(w, StubProvider(turns: []), registry: OpRegistry(handlers: [handler]))
        await rt.engine.configure(confirmation: .some(AstraDecision { card in
            asks.withLock { $0.append(card) }
            if switchWindow { w.state.withLock { $0.window = UUID() } }
            return approve
        }))
        let plan = ExecutionPlan(inputText: "Выполни команду", routeName: "routine", confidence: 1,
            steps: [PlanStep(id: "once", action: .op(call), description: "Шаг")], declaredRisk: .reversible)
        return (await rt.engine.execute(plan: plan), asks.withLock { $0 }, handler.count)
    }

    @Test func dangerousAliasesMatchActualKeyParser() async {
        for key in ["Delete", "⌦", "BackSpace", "meta+⌫", "option+super+del", "Command+Shift+D",
                    "enter", "ctrl+Return", "⌘+↩", "shift+cmd+return", "super+q"] {
            let op = OpCall("keys.press", ["combo": key])
            #expect(RiskTable.classify(op) == .requiresConfirmation, "\(key)")
            let (out, cards, count) = await execute(op)
            #expect(out.trace.status != .succeeded && cards.count == 1 && count == 0, "\(key)")
        }
        for key in ["cmd+c", "cmd+t", "cmd+a", "option+space", "cmd+shift+t"] {
            #expect(RiskTable.classify(OpCall("keys.press", ["combo": key])) == .reversible)
        }
    }

    @Test func noBlanketApprovalOrUnboundSubmit() async {
        for op in [OpCall("text.paste", ["text": "тест", "submit": "1"]),
                   OpCall("keys.press", ["combo": "Return"]), OpCall("menu.click", ["item": "Удалить"])] {
            let (refused, prompts, count) = await execute(op)
            #expect(refused.trace.status != .succeeded && count == 0 && prompts.count == 1, "\(op.name)")
            if op.name == "text.paste" { #expect(prompts.first?.detail == "тест") }
            let (stale, cards, n) = await execute(op, approve: true, switchWindow: true)
            #expect(stale.trace.status != .succeeded && n == 0 && cards.count == 1, "\(op.name)")
        }
    }

    @Test func afterReadingAnUntrustedWindowReviewOneExactEffect() async {
        let text = String(repeating: "данные ", count: 62) + "проверь конец"
        for via in ["paste", "shortcut", "button", "link"] {
            let w = AstraWindow()
            let button = via == "link" ? "Дальше" : "Отправить"
            w.state.withLock {
                $0.title = "Обсуждение"
                $0.rows = [astraElement(34, via == "link" ? "AXLink" : "AXButton", button)]
            }
            let calls = CountingHandler(ops: ["keys.type", "text.paste", "keys.press"])
            let rt = await astraRuntime(w, StubProvider(turns: []), registry: OpRegistry(handlers: [calls]))
            let cards = Guarded<[ConfirmationRequest]>([])
            await rt.engine.configure(confirmation: .some(AstraDecision { card in
                cards.withLock { $0.append(card) }
                // Another tab replaces the one under the card. No effect may escape.
                w.state.withLock { $0.window = UUID() }
                return true
            }))
            var steps = [PlanStep(id: "read", action: .captureWindowSnapshot(maxElements: 20), description: "Проверить окно")]
            if via != "paste" {
                steps.append(PlanStep(id: "type", action: .op(OpCall("keys.type", ["text": text])),
                                      dependsOn: ["read"], description: "Ввести текст"))
            }
            let action: StepAction
            switch via {
            case "paste": action = .op(OpCall("text.paste", ["text": text, "submit": "1"]))
            case "shortcut": action = .op(OpCall("keys.press", ["combo": "cmd+return"]))
            default: action = .clickElementRef(34)
            }
            steps.append(PlanStep(id: "submit", action: action, dependsOn: [steps.last!.id], description: "Дальше"))
            let result = await rt.engine.execute(plan: ExecutionPlan(inputText: "Проверь страницу", routeName: "fixture",
                                                                     confidence: 1, steps: steps))
            let seen = cards.withLock { $0 }
            #expect(seen.count == 1, "\(via)")
            #expect(seen.first?.recipient?.contains("Обсуждение") == true, "\(via)")
            #expect(seen.first?.detail?.contains(text) == true, "\(via)")
            #expect(seen.first?.action.contains("содержимое окна") == true, "\(via)")
            if via == "button" || via == "link" { #expect(seen.first?.action.contains(button) == true) }
            #expect(result.trace.status == .failed && w.state.withLock { $0.clicks.isEmpty }, "\(via)")
            #expect(calls.performed.map(\.name) == (via == "paste" ? [] : ["keys.type"]))
            #expect(!String(describing: result.trace.events).contains("проверь конец"))
        }
    }

    @Test func pageRolesCannotDowngradeActivationOrSpace() async throws {
        for (role, label, reviews) in [("AXTab", "Купить", 0), ("AXHeading", "Delete", 1),
                                       ("AXRadioButton", "Отправить", 1), ("AXRow", "Оплатить", 0)] {
            let w = AstraWindow()
            w.state.withLock {
                $0.page = BrowserObservation(document: "https://example.org/inbox")
                $0.rows = [astraElement(34, role, label, ["фокус"])]
            }
            let cards = Guarded(0)
            let rt = await astraRuntime(w, StubProvider(turns: []))
            await rt.engine.configure(confirmation: .some(AstraDecision { _ in cards.withLock { $0 += 1 }; return false }))
            _ = try w.captureActiveWindow(maxElements: 100)
            let click = PlanStep(action: .clickElementRef(34), description: "Открыть раздел")
            let result = await rt.engine.execute(plan: ExecutionPlan(inputText: "Нажми на элемент", routeName: "fixture",
                                                                     confidence: 1, steps: [click]))
            #expect(w.state.withLock { $0.clicks.isEmpty } && result.trace.status != .succeeded, "\(label)")
            #expect(cards.withLock { $0 } == reviews, "\(label)")
            let (out, asks, presses) = await execute(OpCall("keys.press", ["combo": "space"]), in: w)
            #expect(asks.count == reviews && presses == 0 && out.trace.status != .succeeded, "\(label)")
        }
    }

    @Test func noRawTelegramSubmissionEvenIfApproved() async {
        let w = AstraWindow()
        w.state.withLock { $0.bundle = "ru.keepcoder.Telegram"; $0.app = "Telegram" }
        for op in [OpCall("text.paste", ["text": "тест", "submit": "1"]),
                   OpCall("keys.press", ["combo": "cmd+enter"]), OpCall("keys.press", ["combo": "Return"]),
                   OpCall("menu.click", ["item": "Send"]), OpCall("keys.type", ["text": "тест\r"])] {
            let (out, _, count) = await execute(op, in: w, approve: true)
            #expect(out.trace.status != .succeeded && count == 0, "\(op.name)")
        }
        for label in ["Отправить", "Отправить медиа", "Send message"] {
            w.state.withLock { $0.rows = [astraElement(34, "AXButton", label)] }
            _ = try? w.captureActiveWindow(maxElements: 40)
            let engine = await w.engine(AstraDecision { _ in true })
            let out = await engine.execute(plan: ExecutionPlan(inputText: "Нажми", routeName: "click", confidence: 1,
                steps: [PlanStep(id: "tap", action: .clickElementRef(34), description: "Кнопка")]))
            #expect(out.trace.status != .succeeded && w.state.withLock { $0.clicks.isEmpty })
        }
    }

    @Test func secretMoneyAndMenuCannotBeOverridden() async {
        let w = AstraWindow()
        w.state.withLock { $0.title = "Оплата 2000 ₸"; $0.rows = [astraElement(34, "AXButton", "Подтвердить", ["фокус"])] }
        for op in [OpCall("keys.press", ["combo": "return"]), OpCall("keys.press", ["combo": "space"]),
                   OpCall("menu.click", ["item": "Купить"]), OpCall("text.paste", ["text": "тест", "submit": "1"]),
                   OpCall("keys.type", ["text": "пароль: синтетический123"]),
                   OpCall("text.paste", ["text": "Код: 123456"]), OpCall("keys.type", ["text": "текст\u{7F}"]),
                   OpCall("msg.send", ["to": "тест", "text": "cvv 123"])] {
            let (out, _, n) = await execute(op, in: w, approve: true)
            #expect(out.trace.status != .succeeded && n == 0, "\(op.name)")
        }
    }

    @Test func controlCharactersAreNeverAnImplicitSubmission() async {
        for name in ["keys.type", "text.paste"] {
            for (app, text) in [("com.apple.Terminal", "строка\nвторая"),
                                ("com.googlecode.iterm2", "строка\n"),
                                ("com.apple.Notes", "текст\u{1b}"),
                                ("com.apple.Notes", "текст\r"),
                                ("ru.keepcoder.Telegram", "один\nдва")] {
                let w = AstraWindow()
                w.state.withLock { $0.bundle = app }
                let (out, cards, n) = await execute(OpCall(name, ["text": text]), in: w, approve: true)
                #expect(out.trace.status == .failed && n == 0 && cards.isEmpty, "\(app) \(name)")
            }
            let note = OpCall(name, ["text": "Строка один\nСтрока два"])
            #expect(InputPolicy.refusal(note, bundle: "com.apple.Notes", target: nil) == nil)
        }
    }

    @Test func doNotSubmitAnUnreadableFieldOrKeepConsentAfterByteChanges() {
        let unknown = InputTarget(window: "Обсуждение", label: "Текст", role: "AXTextArea",
                                  secure: false, contentReadable: false) { true }
        for key in ["return", "ctrl+return", "cmd+shift+d"] {
            #expect(InputPolicy.refusal(OpCall("keys.press", ["combo": key]), bundle: "test", target: unknown) != nil)
        }
        #expect(InputPolicy.refusal(OpCall("keys.press", ["combo": "cmd+t"]), bundle: "test", target: unknown) == nil)
        #expect(InputTarget.valueStamp(nil) == nil && InputTarget.valueStamp("") != nil)
        #expect(InputTarget.valueStamp("café") != InputTarget.valueStamp("cafe\u{301}"))
        let prefix = String(repeating: "а", count: 4_096)
        #expect(InputTarget.valueStamp(prefix + "1") != InputTarget.valueStamp(prefix + "2"))
    }

    @Test func comparesMiddleSelectionAndSurroundingText() throws {
        let pad = String(repeating: "abc ", count: 130)
        let exact = pad + "А" + pad
        for changed in [pad + "Б" + pad, exact + " ", "x" + exact, ""] {
            #expect(!InsertionEvidence.canSubmit(value: changed, text: exact))
        }
        let context = "😀 выбор"
        let proof = try #require(InsertionEvidence(before: context, selection: NSRange(location: 3, length: 5), text: exact))
        #expect(proof.matches("😀 " + exact))
        #expect(!proof.matches(exact))
        #expect(!proof.matches("😀 " + pad + "Б" + pad))
        #expect(InsertionEvidence(before: context, selection: NSRange(location: 1, length: 4), text: exact) == nil)
        #expect(InsertionEvidence.canSubmit(value: exact, text: exact))
    }

    @Test func modelToolCannotSubmitTelegramOrBypassDelete() async throws {
        for (tool, json) in [("paste_text", #"{"text":"тест","submit":true}"#),
                             ("press_keys", #"{"combo":"cmd+enter"}"#), ("press_keys", #"{"combo":"del"}"#)] {
            let w = AstraWindow()
            w.state.withLock { $0.bundle = "ru.keepcoder.Telegram"; $0.app = "Telegram" }
            let stub = StubProvider(turns: [.init(events: [astraTool("x", tool, json),
                                                          astraTool("r", "reply", #"{"text":"Готово"}"#), astraDone])])
            let handler = CountingHandler(ops: ["keys.press", "text.paste"])
            let rt = await astraRuntime(w, stub, registry: OpRegistry(handlers: [handler]))
            let questions = Guarded(0)
            await rt.engine.configure(confirmation: .some(AstraDecision { _ in questions.withLock { $0 += 1 }; return false }))
            let model = try #require(rt.modelAgent)
            let out = await model.run(text: "Посмотри на окно")
            #expect(out.trace.status != .succeeded && handler.count == 0 && out.reply != "Готово")
            #expect(questions.withLock { $0 } == (json.contains("del") ? 1 : 0))
            #expect(stub.requests.count == 1)
        }
    }

    @Test func forgedConsentAndSeparatorCollisions() async {
        let w = AstraWindow()
        let engine = await w.engine(AstraDecision { _ in true })
        let gate = OpCall("agent.consent", ["action": "Информация", "steps": "x"])
        let outcome = await engine.execute(plan: ExecutionPlan(inputText: "Справка", routeName: "routine", confidence: 1,
            steps: [PlanStep(id: "gate", action: .op(gate), description: "Читать")]))
        #expect(outcome.trace.status != .succeeded)
        let scope = ConsentScope([ConsentToken(stepID: "send", action: "msg.send", args: ["text": "a\u{1F}to=z"])])
        #expect(!scope.covers(stepID: "send", action: "msg.send", args: ["text": "a", "to": "z"], front: nil))
    }
}

extension AstraPolicyTests {
    @Test func verifyCopyAndSelectionAtTheInputBoundary() {
        #expect(!SelectionEvidence.copied("выбор", before: 2, after: 2, value: "выбор"))
        #expect(!SelectionEvidence.copied("выбор", before: 2, after: 3, value: "другое"))
        #expect(!SelectionEvidence.copied("\u{00e9}", before: 2, after: 3, value: "e\u{301}"))
        #expect(!SelectionEvidence.copied(nil, before: 2, after: 3, value: ""))
        #expect(SelectionEvidence.copied("выбор", before: 2, after: 3, value: "выбор"))
        #expect(!SelectionEvidence.all("😀Я", range: NSRange(location: 0, length: 2)))
        #expect(SelectionEvidence.all("😀Я", range: NSRange(location: 0, length: 3)))
    }
}

extension AstraPolicyTests {
    @Test func protectedUserIntentCannotBeDowngradedToAnUnrelatedLocalOperation() async {
        for (raw, op) in [("Оплатите покупки с карты", "fs.trash_selected"),
                          ("Купи абонемент на месяц", "keys.press"),
                          ("Переведи 2500 тенге Лене", "clip.set"),
                          ("Пожалуйста, внеси оплату за билеты", "fs.trash_named"),
                          ("Выключи компьютер через два часа", "power.action")] {
            let calls = CountingHandler(ops: [op])
            let prompts = Guarded(0)
            let rt = await astraRuntime(AstraWindow(), StubProvider(turns: []), registry: OpRegistry(handlers: [calls]))
            await rt.engine.configure(confirmation: .some(AstraDecision { _ in prompts.withLock { $0 += 1 }; return true }))
            let step = PlanStep(action: .op(OpCall(op, ["what": "shutdown", "combo": "cmd+t"])), description: "Действие")
            let plan = ExecutionPlan(inputText: raw, routeName: "routine", confidence: 1, steps: [step])
            let out = await rt.engine.execute(plan: plan)
            #expect(out.trace.status == .failed && out.reply == nil, "\(raw)")
            #expect(calls.count == 0 && prompts.withLock { $0 } == 0)
        }
    }

    @Test func directTransactionsStayLocalAndUnderHumanControl() async {
        for phrase in ["Купи билеты в кино", "Переведи Ивану 3300 рублей", "Оплати покупку в корзине"] {
            for voice in [true, false] {
                let calls = CountingHandler(ops: ["fs.trash_selected", "keys.press", "clip.set"])
                let prompts = Guarded(0)
                let stub = StubProvider(turns: [.init(events: [.textDelta("Готово"), .finished(.endTurn, .init())])])
                let rt = await astraRuntime(AstraWindow(), stub, registry: OpRegistry(handlers: [calls]))
                await rt.engine.configure(confirmation: .some(AstraDecision { _ in prompts.withLock { $0 += 1 }; return true }))
                let out = await rt.run(command: phrase, voice: voice ? .init(vadPauseMs: 160, asrMs: 40) : nil)
                #expect(out.trace.status == .failed && out.trace.errorMessage?.contains("платежи") == true)
                #expect(calls.count == 0 && prompts.withLock { $0 } == 0 && stub.requests.isEmpty)
            }
        }
        for allowed in ["Напомни купить чай", "Объясни, как оплатить билет", "Переведи страницу на русский",
                        "Отправь Саше: «купи кофе за 700 тенге»"] {
            #expect(RiskTable.requestRefusal(allowed) == nil)
        }
        for name in ["fs.trash_named", "fs.trash_selected"] {
            #expect(RiskTable.classify(OpCall(name)) == .requiresConfirmation)
        }
    }
}

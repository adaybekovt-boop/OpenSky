import Foundation
import Testing
@testable import SkyDriveCore
@testable import SkyDriveUI

@Suite("Without confirmations: what goes at once, what waits a pause, what stays the person's")
struct AutoPolicyTests {
    @Test("money is always the person's; sends and deletions wait a pause; the rest goes on")
    func levels() {
        #expect(RiskTable.autoLevel(for: ConfirmationRequest(action: "Купить: «Купить сейчас»")) == .human)
        #expect(RiskTable.autoLevel(for: ConfirmationRequest(action: "Оплатить: «Pay»")) == .human)
        #expect(RiskTable.autoLevel(for: ConfirmationRequest(action: "Отправить сообщение", recipient: "Анна")) == .pause)
        #expect(RiskTable.autoLevel(for: ConfirmationRequest(action: "Удалить: «Delete»")) == .pause)
        #expect(RiskTable.autoLevel(for: ConfirmationRequest(action: "Закрыть 8 вкладок")) == .go)
        #expect(RiskTable.autoLevel(for: ConfirmationRequest(action: "Выключить Wi-Fi")) == .go)
    }

    @Test @MainActor func spokenLine() {
        #expect(VoiceReply.line(reply: nil, succeeded: true) == "Готово")
        #expect(VoiceReply.line(reply: "  ", succeeded: false) == "Не получилось")
        #expect(VoiceReply.line(reply: "Открыл Gemini. Модель выбрана, генерация идёт.", succeeded: true) == "Открыл Gemini")
    }

    @Test("with confirmations off, a harmless question is answered by itself and the step runs")
    func autoApproveRuns() async {
        let handler = CountingHandler(ops: ["win.close_all"])
        let engine = ExecutionEngine(traceRecorder: TraceRecorder(logFileURL: nil), registry: OpRegistry(handlers: [handler]), confirmation: nil)
        var o = RunOptions()
        o.autoApprove = true
        await engine.setOptions(o)
        let plan = ExecutionPlan(inputText: "закрой все окна", routeName: "t", confidence: 1,
                                 steps: [PlanStep(action: .op(OpCall("win.close_all", ["app": "front"])), description: "Закрыть все окна")])
        let out = await engine.execute(plan: plan)
        #expect(out.trace.status == .succeeded, "\(out.trace.errorMessage ?? "")")
        #expect(handler.count == 1)
    }
}

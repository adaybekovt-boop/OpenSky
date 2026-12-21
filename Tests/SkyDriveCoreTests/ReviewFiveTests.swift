import Foundation
import Testing
@testable import SkyDriveCore

/// The failures an outside review (№5) reproduced; each test is its scenario.
@Suite("Review №5: replayed pastes, loose yes, stop and queue")
struct ReviewFiveTests {
    @Test("a plan that pasted or sent text is never kept or replayed, nor a phrase that points at the conversation")
    func noContentReplay() {
        let paste = PlanStep(id: "p", action: .op(OpCall("text.paste", ["text": "OLD", "submit": "1"])), description: "paste")
        let plan = ExecutionPlan(inputText: "вставь этот промпт и отправь", routeName: "model", confidence: 1, steps: [paste], source: .model)
        #expect(PlanMemory.encode(plan) == nil)
        let stored = PlanMemory.StoredPlan(route: "model", steps: [PlanMemory.StoredStep(id: "m0", deps: [], desc: "paste", kind: "op", op: "text.paste", args: ["text": "OLD"])])
        #expect(PlanMemory.decode(stored, text: "x", catalog: AppCatalog(entries: [])) == nil)
        #expect(PlanMemory.pointsAtConversation(PlanMemory.key(for: "вставь этот промпт")))
        #expect(!PlanMemory.pointsAtConversation(PlanMemory.key(for: "открой заметки и калькулятор")))
    }

    @Test("only a plain «да» confirms; «да, но позже» keeps the question open, «стоп» ends the task")
    func strictYes() async throws {
        #expect(YesNo.classify("да") == .yes)
        #expect(YesNo.classify("Да, отправляй!") == .yes)
        #expect(YesNo.classify("да пожалуйста") == .yes)
        for s in ["да подожди", "да но позже", "хорошо а куда"] { #expect(YesNo.classify(s) == .unclear, "\(s)") }
        #expect(YesNo.classify("да не отправляй") == .no)
        #expect(YesNo.classify("открой заметки") == .notAnswer)
        #expect(YesNo.isStopAll("стоп") && YesNo.isStopAll("хватит уже") && !YesNo.isStopAll("напиши слово стоп"))

        let broker = ConfirmationBroker(timeout: 5)
        let answer = Task { await broker.confirm(ConfirmationRequest(action: "Отправить")) }
        for _ in 0..<100 where broker.pending == nil { try await Task.sleep(for: .milliseconds(5)) }
        #expect(broker.handleSpoken("да, но позже"))
        #expect(broker.pending != nil)              // still asking
        #expect(broker.handleSpoken("да"))
        #expect(await answer.value)
    }

    @Test("a prompt pasted and sent needs no «да» in the table; a messenger asks at run time (PasteOps)")
    func submitIsASend() {
        #expect(RiskTable.classify(OpCall("text.paste", ["text": "x", "submit": "1"])) == .reversible)
        #expect(RiskTable.classify(OpCall("text.paste", ["text": "x"])) == .reversible)
    }

    @Test("a command waiting in line does not run after «Стоп»")
    func queuedAfterStop() async throws {
        let slow = CountingHandler(ops: ["test.slow"], delayMs: 300)
        let engine = ExecutionEngine(traceRecorder: TraceRecorder(logFileURL: nil), registry: OpRegistry(handlers: [slow]))
        func plan(_ name: String) -> ExecutionPlan {
            ExecutionPlan(inputText: name, routeName: "t", confidence: 1, steps: [PlanStep(id: name, action: .op(OpCall("test.slow", ["name": name])), description: name)])
        }
        let a = Task { await engine.execute(plan: plan("a")) }
        try await Task.sleep(for: .milliseconds(50))
        let b = Task { await engine.execute(plan: plan("b")) }
        try await Task.sleep(for: .milliseconds(50))
        await engine.stop()
        _ = await a.value
        let outB = await b.value
        #expect(outB.trace.status == .cancelled)
        #expect(!slow.performed.contains { $0.args["name"] == "b" })
        // A command after the stop runs normally.
        let d = await engine.execute(plan: plan("d"))
        #expect(d.trace.status == .succeeded)
    }

    @Test("dictation keeps its words; app names are fixed only where an app is expected")
    func dictationUntouched() {
        #expect(SpeechTextProcessor.normalizeASRPhonetics("напечатай бриф про сафари") == "напечатай бриф про сафари")
        #expect(SpeechTextProcessor.normalizeASRPhonetics("открой сафари") == "открой Safari")
    }
}

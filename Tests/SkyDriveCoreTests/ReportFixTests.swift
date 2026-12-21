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
}

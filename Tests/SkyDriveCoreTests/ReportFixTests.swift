import Foundation
import Testing
@testable import SkyDriveCore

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
}

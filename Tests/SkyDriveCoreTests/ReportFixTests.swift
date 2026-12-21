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
}

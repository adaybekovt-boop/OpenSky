import Foundation
import Testing
@testable import SkyDriveCore

final class PresenterCount: @unchecked Sendable {
    private let lock = NSLock()
    private var n = 0
    var count: Int { lock.withLock { n } }
    func hit() { lock.withLock { n += 1 } }
}

@Suite("Visible actions: the pointer flies first, nothing visible runs in tests")
struct VisibleActionsTests {
    private func app() -> AppEntry {
        AppEntry(bundleID: "test.visible.app", englishName: "Visible", localizedName: "Visible", aliases: [],
                 appURL: URL(fileURLWithPath: "/fixtures/Visible.app"), urlSchemes: [], hasScriptingDictionary: false)
    }

    @Test("a flight is quick: across the screen in at most 0.4 s, a short hop in about 0.15 s")
    func quickFlight() {
        #expect(CursorFlight(from: .zero, to: CGPoint(x: 1600, y: 900)).duration <= 0.4 + 0.001)
        #expect(CursorFlight(from: .zero, to: CGPoint(x: 60, y: 0)).duration < 0.17)
    }

    @Test("with an interceptor (tests) the Dock and Spotlight are never touched and the pointer is not asked to fly")
    func interceptedStaysInvisible() async {
        let hand = URLWorkspaceHand()
        hand.interceptor = { _ in true }
        let engine = ExecutionEngine(urlHand: hand, traceRecorder: TraceRecorder(logFileURL: nil), catalog: AppCatalog(entries: [app()]),
                                     tables: .empty, registry: OpRegistry(handlers: []))
        await engine.trackFixtureActivations()
        let calls = PresenterCount()
        await engine.setPresenter { _, _, _ in calls.hit() }
        let plan = ExecutionPlan(inputText: "открой Visible", routeName: "app.open", confidence: 1,
                                 steps: [PlanStep(id: "s1", action: .openApp(app()), description: "Открыть Visible")])
        let outcome = await engine.execute(plan: plan)
        #expect(outcome.trace.status == .succeeded)
        #expect(calls.count == 0)
    }

    @Test("a step with nothing on screen to point at is not presented")
    func noTargetNoFlight() async {
        let handler = CountingHandler(ops: ["test.plain"])
        let engine = ExecutionEngine(traceRecorder: TraceRecorder(logFileURL: nil), catalog: AppCatalog(entries: []), tables: .empty,
                                     registry: OpRegistry(handlers: [handler]))
        let calls = PresenterCount()
        await engine.setPresenter { _, _, _ in calls.hit() }
        let plan = ExecutionPlan(inputText: "t", routeName: "t", confidence: 1,
                                 steps: [PlanStep(id: "s1", action: .op(OpCall("test.plain", [:])), description: "t")])
        let outcome = await engine.execute(plan: plan)
        #expect(outcome.trace.status == .succeeded)
        #expect(calls.count == 0)
    }

    @Test("a dry run never presents either")
    func dryRunInvisible() async {
        let engine = ExecutionEngine(traceRecorder: TraceRecorder(logFileURL: nil), catalog: AppCatalog(entries: [app()]), tables: .empty,
                                     registry: OpRegistry(handlers: []))
        var options = RunOptions(); options.dryRun = true
        await engine.configure(options: options)
        let calls = PresenterCount()
        await engine.setPresenter { _, _, _ in calls.hit() }
        let plan = ExecutionPlan(inputText: "открой Visible", routeName: "app.open", confidence: 1,
                                 steps: [PlanStep(id: "s1", action: .openApp(app()), description: "Открыть Visible")])
        _ = await engine.execute(plan: plan)
        #expect(calls.count == 0)
    }

    @Test("pointer targets come only from steps that work on something on screen")
    func targetKinds() {
        let none = PlanStep(id: "s", action: .op(OpCall("vol.set", ["level": "30"])), description: "Громкость")
        #expect(VisibleOpener.target(for: none, axFrame: { _ in nil }) == nil)
        let click = PlanStep(id: "c", action: .clickElementRef(3), description: "Нажать")
        let r = CGRect(x: 10, y: 20, width: 30, height: 40)
        let t = VisibleOpener.target(for: click, axFrame: { $0 == 3 ? r : nil })
        #expect(t?.0 == r && t?.1 == true)
    }

    @Test("an auto-hidden Dock icon below the screen edge is pulled back onto the screen")
    @MainActor func onScreen() {
        guard let s = AXQuick.screens.first else { return }
        let below = CGRect(x: s.midX, y: s.maxY + 40, width: 50, height: 50)
        #expect(AXQuick.onScreen(below).minY < s.maxY)
    }
}

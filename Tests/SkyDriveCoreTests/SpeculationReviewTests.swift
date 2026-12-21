import Foundation
import Testing
@testable import SkyDriveCore

/// Order of starts and ends across speculative and real steps.
private final class OrderLog: @unchecked Sendable {
    private let lock = NSLock()
    private var items: [String] = []
    func add(_ s: String) { lock.withLock { items.append(s) } }
    var all: [String] { lock.withLock { items } }
}

/// A hand that cannot be interrupted once it started (like an AppleScript round trip to a browser).
private struct SlowOp: OperationHandler {
    let ops: [String]
    let log: OrderLog
    let ms: Int
    func tier(of op: OpCall) -> HandTier { .appScript }
    func perform(_ op: OpCall, context: ExecContext) async throws -> HandActionResult {
        log.add("start \(op.name)")
        await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
            DispatchQueue.global().asyncAfter(deadline: .now() + .milliseconds(ms)) { c.resume() }
        }
        log.add("end \(op.name)")
        return HandActionResult(tier: .appScript, summary: op.name, reply: "1. Вкладка — example.com")
    }
}

/// Published (live) and staged reads kept apart, like SwiftAX.
private final class StagingSnapshots: WindowSnapshotEngine, @unchecked Sendable {
    let engineName = "StageAX"
    private let lock = NSLock()
    private var live: WindowSnapshot?
    private var aside: [UUID: WindowSnapshot] = [:]
    var windowStillSame = true
    private func read(_ title: String) -> WindowSnapshot {
        WindowSnapshot(appName: "Test", bundleID: nil, windowTitle: title,
                       elements: [SnapshotElement(ref: 1, axRole: "AXButton", russianRole: "кнопка", title: title)],
                       durationMs: 1, visitedNodeCount: 1, truncated: false, engineName: engineName)
    }
    init() { live = read("старый снимок") }
    func isAccessibilityTrusted() -> Bool { true }
    func captureActiveWindow(maxElements: Int) throws -> WindowSnapshot { let s = read("живой"); lock.withLock { live = s }; return s }
    func captureApplication(pid: pid_t, appName: String, bundleID: String?, maxElements: Int) throws -> WindowSnapshot { try captureActiveWindow(maxElements: maxElements) }
    func stageActiveWindow(maxElements: Int) throws -> StagedSnapshot {
        let st = StagedSnapshot(snapshot: read("ранний"))
        lock.withLock { aside[st.id] = st.snapshot }
        return st
    }
    func adoptStaged(_ id: UUID) -> WindowSnapshot? {
        lock.withLock {
            guard windowStillSame, let s = aside.removeValue(forKey: id) else { return nil }
            live = s
            return s
        }
    }
    func click(ref: Int) throws -> ClickedElementInfo { throw HandError.elementNotFound("@\(ref)") }
    func clickByName(_ query: String, preferredRole: String?) throws -> ClickedElementInfo { throw HandError.elementNotFound(query) }
    func latestSnapshot() -> WindowSnapshot? { lock.withLock { live } }
}

private let brave = AppEntry(bundleID: "test.review.brave", englishName: "Brave", localizedName: "Brave", aliases: ["Brave", "Брейв"],
                             appURL: URL(fileURLWithPath: "/test/Brave.app"), urlSchemes: [], hasScriptingDictionary: false)

private func runtime(_ handlers: [any OperationHandler] = [], snapshots: any WindowSnapshotEngine = StagingSnapshots()) async -> SkyDriveRuntime {
    let rt = SkyDriveRuntime(catalog: AppCatalog(entries: [brave]), store: nil, traceRecorder: TraceRecorder(logFileURL: nil),
                             snapshotEngine: snapshots, library: nil, registry: OpRegistry(handlers: handlers))
    let hand = await rt.engine.urlHand
    hand.interceptor = { _ in true }
    return rt
}

@Suite("Speculation review findings 8–11")
struct SpeculationReviewTests {
    @Test("8: a real run never interleaves with a speculative step, and the late read is dropped")
    func realRunIsolated() async throws {
        let log = OrderLog()
        // The real run waits at most 150 ms for the read in flight, so the read must be shorter than that (60 ms), and the real run
        // starts only once the read has begun (a loaded runner may start the read late: then there would be nothing to wait for).
        let rt = await runtime([SlowOp(ops: ["br.tabs.list"], log: log, ms: 60), SlowOp(ops: ["test.b"], log: log, ms: 20)])
        let gate = SpeculationGate()
        let epoch = await rt.engine.stopEpoch
        let spec = Task { await rt.engine.speculate(.listTabs(browser: "auto"), revision: 0, gate: gate, epoch: epoch) }
        let waitUntil = ContinuousClock.now + .seconds(5)
        while !log.all.contains("start br.tabs.list"), ContinuousClock.now < waitUntil { try await Task.sleep(for: .milliseconds(2)) }
        let plan = ExecutionPlan(inputText: "b", routeName: "test", confidence: 1,
                                 steps: [PlanStep(action: .op(OpCall("test.b", [:])), description: "b")])
        let out = await rt.engine.execute(plan: plan)
        let late = await spec.value
        #expect(out.trace.status == .succeeded)
        #expect(log.all == ["start br.tabs.list", "end br.tabs.list", "start test.b", "end test.b"])
        #expect(late == nil)                                       // the real run revoked it: its result is not used
        #expect(!gate.allows(0))
    }

    @Test("9: a phrase that lost its target resets stability; a step that never started can run later")
    func ledgerStability() {
        var l = SpeculationLedger()
        let open = SpeculativeIntent.steps([.openApp(brave)])
        #expect(l.observe(open, text: "открой брейв", incomplete: false, stableCount: 2).start.isEmpty)
        #expect(l.observe(.none, text: "открой брейв и", incomplete: false, stableCount: 2).invalidated)  // new words, no target
        #expect(l.observe(open, text: "открой брейв", incomplete: false, stableCount: 2).start.isEmpty)    // streak starts again
        let go = l.observe(open, text: "открой брейв", incomplete: false, stableCount: 2).start
        #expect(go.map(\.key) == ["open:test.review.brave"])
        // No new words (the same text again) is not a lost target.
        var held = SpeculationLedger()
        _ = held.observe(open, text: "открой брейв", incomplete: false, stableCount: 2)
        #expect(!held.observe(.none, text: "открой брейв", incomplete: false, stableCount: 2).invalidated)

        // Planned but refused before any effect: it is not «started», a later version may run it.
        l.dispatch(go[0])
        l.refused(go[0])
        #expect(l.observe(.invalidate("revised"), incomplete: false, stableCount: 2).invalidated)
        _ = l.observe(open, text: "открой брейв ну", incomplete: false, stableCount: 2)
        #expect(l.observe(open, text: "открой брейв ну", incomplete: false, stableCount: 2).start.map(\.key) == ["open:test.review.brave"])
    }

    @Test("10: the old phrase's settle never wipes the next phrase; a late undo survives cancellation")
    func settleKeepsNextPhrase() async throws {
        let log = OrderLog()
        let library = try #require(CommandLibrary.load(knownOps: OpRegistry.allKnownOps))
        let rt = SkyDriveRuntime(catalog: AppCatalog(entries: [brave]), store: nil, traceRecorder: TraceRecorder(logFileURL: nil),
                                 snapshotEngine: StagingSnapshots(), library: library,
                                 registry: OpRegistry(handlers: [SlowOp(ops: ["br.tabs.list"], log: log, ms: 250)]))
        let hands = OrderLog()
        let hand = await rt.engine.urlHand
        hand.interceptor = { i in if case .hideApp = i { hands.add("hide") } else { hands.add("open") }; return true }
        let vc = VoiceSessionController(runtime: rt)
        try await vc.startListening(using: { _ in 0 })
        await vc.feedInterimForTesting("закрой все вкладки", inline: false)     // a slow tab search starts
        try await Task.sleep(for: .milliseconds(20))
        let oldFinal = Task { await vc.settleSpeculationForTesting() }          // the old phrase ends…
        try await Task.sleep(for: .milliseconds(20))
        await vc.stopListening()                                                // …Stop, and a new phrase starts
        try await vc.startListening(using: { _ in 0 })
        await vc.feedInterimForTesting("открой брейв")
        await vc.feedInterimForTesting("открой брейв")
        _ = await oldFinal.value
        let report = await vc.settleSpeculationForTesting()
        #expect(report.records.contains { $0.kind == .openApp(brave) })        // the new phrase kept its launch

        // An undo that runs in a cancelled task still hides (it is cleanup, not a new step).
        let undo = Task { () -> Bool in
            withUnsafeCurrentTask { $0?.cancel() }
            let launched = SpeculativeRecord(kind: .openApp(brave), revision: 0, startedAt: .now, finishedAt: .now, ok: true,
                                             summary: "", launchedApp: true, result: nil)
            return await rt.engine.undoSpeculativeLaunch(launched)
        }
        #expect(await undo.value)
        #expect(hands.all.contains("hide"))
    }

    @Test("11: an early window read does not replace the live snapshot until the final command adopts it")
    func earlyReadStaysAside() async throws {
        let snaps = StagingSnapshots()
        let rt = await runtime(snapshots: snaps)
        let rec = try #require(await rt.engine.speculate(.readWindow, revision: 0, gate: SpeculationGate(), epoch: await rt.engine.stopEpoch))
        #expect(rec.ok)
        #expect(snaps.latestSnapshot()?.windowTitle == "старый снимок")       // refs the user sees are untouched

        // The final plan adopts it only while the window is the same one…
        let out = await rt.run(command: "снимок окна", voice: .init(vadPauseMs: 300, asrMs: 50), speculation: SpeculationReport(records: [rec]))
        #expect(out.snapshot?.windowTitle == "ранний" && snaps.latestSnapshot()?.windowTitle == "ранний")
        // …otherwise (another tab or chat, same bundle id) the window is read again.
        let rec2 = try #require(await rt.engine.speculate(.readWindow, revision: 0, gate: SpeculationGate(), epoch: await rt.engine.stopEpoch))
        snaps.windowStillSame = false
        let out2 = await rt.run(command: "снимок окна", voice: .init(vadPauseMs: 300, asrMs: 50), speculation: SpeculationReport(records: [rec2]))
        #expect(out2.snapshot?.windowTitle == "живой")
        #expect(!out2.trace.events.contains { $0.stage == .speculativeReused })
    }
}

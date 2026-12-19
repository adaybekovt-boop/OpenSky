import Foundation
import Testing
@testable import SkyDriveCore

private func chain(_ n: Int) -> ExecutionPlan {
    let steps = (0..<n).map { i in
        PlanStep(id: "s\(i)", action: .op(OpCall("test.slow", ["name": "s\(i)"])), dependsOn: i > 0 ? ["s\(i - 1)"] : [], description: "шаг \(i + 1)")
    }
    return ExecutionPlan(inputText: "пять шагов", routeName: "test.five", confidence: 1, steps: steps, declaredRisk: .reversible)
}

private final class Recorder: AgentEventSink, @unchecked Sendable {
    private let lock = NSLock()
    private var _events: [AgentEvent] = []
    var events: [AgentEvent] { lock.withLock { _events } }
    func emit(_ event: AgentEvent) { lock.withLock { _events.append(event) } }
}

@Suite("Stop and pause")
struct StopTests {
    @Test("double Esc: two presses close together, anything in between breaks the pair")
    func doubleTap() {
        var d = DoubleTapDetector(interval: 0.45)
        #expect(d.press(at: 10.0) == false)
        #expect(d.press(at: 10.3) == true)
        #expect(d.press(at: 10.4) == false)      // pair was consumed
        #expect(d.press(at: 11.5) == false)      // too slow
        #expect(d.press(at: 11.7) == true)
        #expect(d.press(at: 20) == false)
        d.otherKey()
        #expect(d.press(at: 20.1) == false)      // a key in between
    }

    @Test("a five-step series cut by double Esc: no step starts after the stop (per Trace)")
    func stopsFiveSteps() async throws {
        let handler = CountingHandler(ops: ["test.slow"], delayMs: 140)
        let engine = ExecutionEngine(traceRecorder: TraceRecorder(logFileURL: nil), catalog: AppCatalog(entries: []), tables: .empty,
                                     registry: OpRegistry(handlers: [handler]))
        let sink = Recorder()
        await engine.configure(events: .some(sink))

        let run = Task { await engine.execute(plan: chain(5)) }
        // The same code path the event tap drives: Esc pressed twice, 180 ms apart, ~200 ms into the run.
        try await Task.sleep(for: .milliseconds(200))
        var detector = DoubleTapDetector()
        let t0 = ProcessInfo.processInfo.systemUptime
        _ = detector.press(at: t0)
        try await Task.sleep(for: .milliseconds(180))
        let fired = detector.press(at: ProcessInfo.processInfo.systemUptime)
        #expect(fired)
        if fired { await engine.stop() }

        let outcome = await run.value
        let events = outcome.trace.events
        let stopIndex = try #require(events.firstIndex { $0.stage == .stopRequested })
        let startedAfter = events[(stopIndex + 1)...].filter { $0.stage == .stepStarted }
        let startedBefore = events[..<stopIndex].filter { $0.stage == .stepStarted }
        #expect(startedAfter.isEmpty, "steps started after the stop: \(startedAfter.map(\.detail))")
        #expect(startedBefore.count >= 1 && startedBefore.count < 5)
        #expect(outcome.trace.status == .cancelled)
        #expect(handler.count < 5)
        #expect(sink.events.contains(.stopped))
    }

    @Test("the real user's mouse or keys pause the series; it goes on after a quiet moment")
    func userPauses() async throws {
        let handler = CountingHandler(ops: ["test.slow"], delayMs: 5)
        let engine = ExecutionEngine(traceRecorder: TraceRecorder(logFileURL: nil), catalog: AppCatalog(entries: []), tables: .empty,
                                     registry: OpRegistry(handlers: [handler]))
        let gate = UserActivityGate(quiet: 0.3)
        await engine.configure(activityGate: .some(gate))
        gate.touch()
        let started = ContinuousClock.now
        let outcome = await engine.execute(plan: chain(2))
        let elapsed = started.duration(to: .now)
        #expect(elapsed >= .milliseconds(250), "the series must wait for the user to be quiet, took \(elapsed)")
        #expect(outcome.trace.events.contains { $0.stage == .userPause })
        #expect(outcome.trace.events.contains { $0.stage == .userResume })
        #expect(outcome.trace.status == .succeeded)
    }

    @Test("a newer command replaces the running one; runs never share state, and a stop is counted")
    func runsDoNotOverlap() async throws {
        let handler = CountingHandler(ops: ["test.slow"], delayMs: 120)
        let engine = ExecutionEngine(traceRecorder: TraceRecorder(logFileURL: nil), catalog: AppCatalog(entries: []), tables: .empty,
                                     registry: OpRegistry(handlers: [handler]))
        let first = Task { await engine.execute(plan: chain(4)) }
        try await Task.sleep(for: .milliseconds(150))
        let second = Task { await engine.execute(plan: chain(1)) }
        let a = await first.value, b = await second.value
        #expect(a.trace.status == .cancelled)
        #expect(b.trace.status == .succeeded)
        #expect(handler.count <= 3, "the replaced run kept going: \(handler.count)")
        let before = await engine.stopEpoch
        await engine.stop()
        #expect(await engine.stopEpoch == before + 1)
        // after a stop the next command runs normally
        let c = await engine.execute(plan: chain(1))
        #expect(c.trace.status == .succeeded)
    }

    @Test("stop also ends a pause")
    func stopEndsPause() async throws {
        let handler = CountingHandler(ops: ["test.slow"], delayMs: 5)
        let engine = ExecutionEngine(traceRecorder: TraceRecorder(logFileURL: nil), catalog: AppCatalog(entries: []), tables: .empty,
                                     registry: OpRegistry(handlers: [handler]))
        let gate = UserActivityGate(quiet: 5)
        await engine.configure(activityGate: .some(gate))
        gate.touch()
        let run = Task { await engine.execute(plan: chain(3)) }
        try await Task.sleep(for: .milliseconds(150))
        await engine.stop()
        let outcome = await run.value
        #expect(outcome.trace.status == .cancelled)
        #expect(handler.count == 0)
    }

    @Test("cursor flight: soft arc, a hint of overshoot, lands on the target; «выкл» does not animate")
    func flight() {
        let f = CursorFlight(from: CGPoint(x: 100, y: 700), to: CGPoint(x: 900, y: 200))
        #expect(f.position(at: 0) == f.from)
        let end = f.position(at: f.duration * 4)
        #expect(abs(end.x - 900) < 3 && abs(end.y - 200) < 3)
        #expect(f.overshoot > 0.003 && f.overshoot < 0.06, "overshoot \(f.overshoot)")
        // a long flight overshoots by a few points, not by tens of points, and nothing snaps at the end
        let long = CursorFlight(from: .zero, to: CGPoint(x: 1000, y: 0))
        #expect(long.overshoot * 1000 < 10, "overshoot \(long.overshoot * 1000) pt")
        let almost = long.position(at: long.duration * 0.999), last = long.samples().points.last!
        #expect(hypot(almost.x - last.x, almost.y - last.y) < 1.5)
        #expect(long.duration <= 0.62 + 0.001)
        // the arc leaves the straight line
        let mid = f.position(at: f.duration * 0.4)
        let line = CGPoint(x: 100 + (900 - 100) * 0.4, y: 700 + (200 - 700) * 0.4)
        #expect(hypot(mid.x - line.x, mid.y - line.y) > 10)
        // starts slowly: the first 5 % of the time covers far less than 5 % of the way
        #expect(f.progress(at: f.duration * 0.05) < 0.03)
        #expect(CursorFlight(from: .zero, to: CGPoint(x: 500, y: 0), speed: .slow).duration > CursorFlight(from: .zero, to: CGPoint(x: 500, y: 0)).duration * 1.5)
        #expect(CursorFlight(from: .zero, to: CGPoint(x: 500, y: 0), speed: .off).duration == 0)
        let s = f.samples()
        #expect(s.points.count == s.keyTimes.count && s.keyTimes.first == 0 && s.keyTimes.last == 1)
    }
}

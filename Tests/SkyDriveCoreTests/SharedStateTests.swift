import Foundation
import Testing
@testable import SkyDriveCore

/// The classes whose state moved into `Guarded` (plan §7.2.1): many tasks at once change nothing that a single one would not.
@Suite("Shared state behind Guarded")
struct SharedStateTests {
    @Test("a trace session kept by many tasks has every mark, and first_action once")
    func traceSession() async {
        let session = TraceSession(inputText: "тест")
        await withTaskGroup(of: Void.self) { group in
            for _ in 0..<300 { group.addTask { session.mark(.stepStarted) } }
            for _ in 0..<50 { group.addTask { session.mark(.firstAction) } }
        }
        let snap = session.snapshot()
        #expect(snap.events.filter { $0.stage == .stepStarted }.count == 300)
        #expect(snap.events.filter { $0.stage == .firstAction }.count == 1)
        let done = session.finish(status: .succeeded, summary: "ok")
        #expect(done.status == .succeeded)
        #expect(done.events.last?.stage == .completed)
    }

    @Test("an undo stack filled from many tasks keeps them all, newest on top, and tells its listener each time")
    func undoCenter() async {
        let center = UndoCenter(capacity: 1000)
        let heard = Guarded(0)
        center.onChange = { _ in heard.withLock { $0 += 1 } }
        await withTaskGroup(of: Void.self) { group in
            for i in 0..<300 {
                group.addTask { _ = center.record(steps: [UndoRecord(title: "шаг \(i)", inverse: [OpCall("test.set", ["v": "\(i)"])])]) }
            }
        }
        #expect(center.count == 300)
        let told = heard.withLock { $0 }
        #expect(told == 300)
        var popped = 0
        while center.pop() != nil { popped += 1 }
        #expect(popped == 300 && !center.canUndo)
    }

    @Test("the activity gate reads its own clock: active right after a touch, idle after the quiet time")
    func activityGate() {
        let now = Guarded(100.0)
        let gate = UserActivityGate(quiet: 5, clock: { now.withLock { $0 } })
        #expect(!gate.isActive)
        gate.touch()
        #expect(gate.isActive)
        #expect(gate.remaining == 5)
        now.withLock { $0 += 3 }
        #expect(gate.remaining == 2)
        now.withLock { $0 += 3 }
        #expect(!gate.isActive && gate.remaining == 0)
    }

    @Test("written texts get their ids one by one from many tasks, and the oldest are dropped past the limit")
    func conversationMemory() async {
        let memory = ConversationMemory(window: 1000, maxTurns: 10, maxArtifacts: 5)
        let ids = Guarded([String]())
        await withTaskGroup(of: Void.self) { group in
            for i in 0..<200 {
                group.addTask { if let id = memory.register("текст \(i)") { ids.withLock { $0.append(id) } } }
            }
        }
        let all = ids.withLock { $0 }
        #expect(Set(all).count == 200)
        #expect(memory.artifact("A200") != nil)
        #expect(memory.artifact("A1") == nil)
        let rendered = memory.render() ?? ""
        #expect(rendered.contains("<artifact id=") && rendered.contains("<recent_conversation>"))
        memory.clear()
        #expect(memory.isEmpty)
    }

    @Test("the stub provider hands out its turns once each, whoever asks, and counts the requests")
    func stubProvider() async throws {
        let turns = (0..<50).map { i in StubProvider.Turn(events: [.finished(.endTurn, ModelUsage())], delaysMs: [], failure: i % 7 == 0 ? .noKey : nil) }
        let stub = StubProvider(turns: turns)
        let request = ModelRequest(system: "s", tools: [], messages: [], speed: .fast)
        let served = Guarded(0)
        await withTaskGroup(of: Void.self) { group in
            for _ in 0..<60 {
                group.addTask {
                    do { for try await _ in stub.stream(request) {} } catch { }
                    served.withLock { $0 += 1 }
                }
            }
        }
        #expect(stub.requests.count == 60)
        #expect(served.withLock { $0 } == 60)
        await stub.warmUp(system: "", tools: [], speed: .fast)
        #expect(stub.warmUps == 1)
    }

    @Test("a fallback provider keeps its switch listener, and the routing policy its flag, whoever reads them")
    func smallSwitches() {
        let policy = RoutingPolicy()
        #expect(!policy.simpleOnly)
        policy.simpleOnly = true
        #expect(policy.simpleOnly)
        let fallback = FallbackProvider(primary: StubProvider(turns: []), secondary: StubProvider(turns: []))
        #expect(fallback.onSwitch == nil)
        fallback.onSwitch = { _, _ in }
        #expect(fallback.onSwitch != nil)
    }
}

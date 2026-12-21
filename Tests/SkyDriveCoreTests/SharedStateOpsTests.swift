import Foundation
import Testing
@testable import SkyDriveCore

/// The classes that talk to the system, after their state moved into `Guarded` (plan §7.2.1).
@Suite("Shared state behind Guarded: engine side")
struct SharedStateOpsTests {
    @Test("many questions at once are asked one at a time, each gets its own answer, and nothing is left open")
    func brokerQueue() async {
        let broker = ConfirmationBroker(timeout: 30)
        let open = Guarded((now: 0, most: 0))
        broker.onWaiting = { _ in open.withLock { $0.now += 1; $0.most = max($0.most, $0.now) } }
        broker.onResolved = { _ in open.withLock { $0.now -= 1 } }
        let answered = Guarded(0)
        await withTaskGroup(of: Bool.self) { group in
            for i in 0..<20 { group.addTask { await broker.confirm(ConfirmationRequest(action: "вопрос \(i)")) } }
            group.addTask {
                // the person says «да» to every question, as soon as it is on the screen
                while answered.withLock({ $0 }) < 20 {
                    if broker.answer(yes: true) { answered.withLock { $0 += 1 } } else { try? await Task.sleep(for: .milliseconds(2)) }
                }
                return true
            }
            var yes = 0
            for await ok in group where ok { yes += 1 }
            #expect(yes == 21)           // twenty questions and the one that answers
        }
        let state = open.withLock { $0 }
        #expect(state.now == 0)
        #expect(state.most <= 1, "two questions were open at once")
        #expect(broker.pending == nil)
    }

    @Test("the speculation gate lets an effect through only for the current revision of an open phrase")
    func speculationGate() {
        let gate = SpeculationGate()
        #expect(gate.allows(0))
        gate.set(revision: 3)
        #expect(gate.allows(3) && !gate.allows(2))
        gate.close()
        #expect(!gate.allows(3))
        gate.reset()
        #expect(gate.allows(0) && !gate.allows(3))
    }

    @Test("closed tabs come back newest first, at most fifty are kept, and what came back another way is forgotten")
    func closedTabs() async {
        let stack = ClosedTabStack()
        await withTaskGroup(of: Void.self) { group in
            for i in 0..<80 {
                group.addTask {
                    stack.push([TabInfo(windowID: "w", windowIndex: 1, tabID: "t\(i)", index: i, title: "вкладка \(i)", url: "https://example.invalid/\(i)", active: false)])
                }
            }
        }
        var count = 0
        while stack.pop() != nil { count += 1 }
        #expect(count == 50)
        stack.push([TabInfo(windowID: "w", windowIndex: 1, tabID: "a", index: 1, title: "a", url: "https://a.invalid", active: false),
                    TabInfo(windowID: "w", windowIndex: 1, tabID: "b", index: 2, title: "b", url: "https://b.invalid", active: false),
                    TabInfo(windowID: "w", windowIndex: 1, tabID: "c", index: 3, title: "blank", url: "about:blank", active: false)])
        stack.discard(urls: ["https://b.invalid"])
        #expect(stack.pop()?.url == "https://a.invalid")
        #expect(stack.pop() == nil)
    }

    @Test("a recent mark is recent only for a while; a pending paste target is taken once")
    func marks() {
        let mark = RecentMark()
        #expect(!mark.within(60))
        mark.mark()
        #expect(mark.within(60))
        #expect(!mark.within(0))
        let pending = PendingTargets()
        #expect(pending.take(for: "привет") == nil)
        pending.set(nil, for: "привет")
        let first = pending.take(for: "привет")
        #expect(first != nil)                    // asked, but the target could not be read then
        #expect(pending.take(for: "привет") == nil)
    }

    @Test("a model agent keeps its speed and limits, whoever reads them")
    func agentSettings() {
        let catalog = AppCatalog(entries: [])
        let library = CommandLibrary(commands: [], tables: .empty, knownOps: nil)
        let engine = ExecutionEngine(traceRecorder: TraceRecorder(logFileURL: nil))
        let agent = ModelAgent(provider: StubProvider(turns: []), engine: engine, catalog: catalog, library: library, speed: .fast)
        #expect(agent.speed == .fast && agent.maxTurns == 8 && agent.maxTokens == 2048)
        agent.speed = .accurate
        #expect(agent.maxTurns == 10)
        agent.maxTurns = 2
        #expect(agent.speed == .accurate && agent.maxTurns == 2)
    }
}

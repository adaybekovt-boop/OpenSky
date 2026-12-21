import Foundation
import Testing
@testable import SkyDriveCore

func astraElement(_ ref: Int, _ role: String, _ title: String, _ states: [String] = []) -> SnapshotElement {
    SnapshotElement(ref: ref, axRole: role, russianRole: role, title: title, states: states)
}

struct AstraDecision: ConfirmationProvider {
    let decide: @Sendable (ConfirmationRequest) -> Bool
    func confirm(_ request: ConfirmationRequest) async -> Bool { decide(request) }
}

/// The current UI and the last observation are deliberately different objects.
final class AstraWindow: AXIdentityProviding, BrowserObservationSource, Sendable {
    struct State: Sendable {
        var app = "Brave"
        var bundle = "com.brave.Browser"
        var title = "Каталог"
        var window = UUID()
        var revision = UUID()
        var rows = [astraElement(34, "AXButton", "Дальше")]
        var clicks: [Int] = []
        var reads = 0
        var permission = true
        var last: WindowSnapshot?
        var page: BrowserObservation?
        var chat = AstraChatState()
        var key: AXWindowIdentity?
        var onRead: (@Sendable (inout State) -> Void)?
        var onClick: (@Sendable (inout State, Int) -> Void)?
        var pid: pid_t = 1234
        var front: FrontApp { FrontApp(pid: pid, bundleID: bundle, name: app) }
    }

    let engineName = "AstraFixture"
    let state = Guarded(State())
    func isAccessibilityTrusted() -> Bool { state.withLock { $0.permission } }
    func latestSnapshot() -> WindowSnapshot? { state.withLock { $0.last } }
    func currentIdentity() -> AXWindowIdentity? { state.withLock { $0.key } }
    func browserObservation() -> BrowserObservation? { state.withLock { $0.page } }
    func captureActiveWindow(maxElements: Int) throws -> WindowSnapshot {
        try Task.checkCancellation()
        return try state.withLock { s in
            guard s.permission else { throw HandError.accessibilityPermissionDenied }
            s.reads += 1
            let read = s.onRead
            read?(&s)
            let result = WindowSnapshot(appName: s.app, bundleID: s.bundle, windowTitle: s.title,
                elements: Array(s.rows.prefix(maxElements)), durationMs: 0.25, visitedNodeCount: s.rows.count,
                truncated: s.rows.count > maxElements, engineName: engineName)
            s.key = AXWindowIdentity(window: s.window, revision: s.revision)
            s.last = result
            return result
        }
    }
    func captureApplication(pid: pid_t, appName: String, bundleID: String?, maxElements: Int) throws -> WindowSnapshot {
        try captureActiveWindow(maxElements: maxElements)
    }
    func click(ref: Int) throws -> ClickedElementInfo {
        try state.withLock { s in
            guard let target = s.rows.first(where: { $0.ref == ref }) else { throw HandError.elementNotFound("ref") }
            s.clicks.append(ref)
            let clicked = s.onClick
            clicked?(&s, ref)
            return ClickedElementInfo(ref: ref, russianRole: target.russianRole, title: target.title, actionUsed: "AXPress", durationMs: 1)
        }
    }
    func clickByName(_ query: String, preferredRole: String?) throws -> ClickedElementInfo {
        let ref = state.withLock { $0.rows.first?.ref }
        guard let ref else { throw HandError.elementNotFound(query) }
        return try click(ref: ref)
    }
    func engine(_ broker: (any ConfirmationProvider)? = nil) async -> ExecutionEngine {
        let hand = URLWorkspaceHand()
        hand.interceptor = { _ in true }
        let engine = ExecutionEngine(urlHand: hand, axHand: AccessibilityHand(snapshotEngine: self),
                                     traceRecorder: TraceRecorder(logFileURL: nil))
        await engine.setFrontAppResolver { [state] in state.withLock { $0.front } }
        await engine.configure(confirmation: .some(broker))
        return engine
    }
}

@Suite struct AstraAXTests {
    private func plan(_ action: StepAction) -> ExecutionPlan {
        ExecutionPlan(inputText: "Нажми", routeName: "fixture", confidence: 1,
                      steps: [PlanStep(id: "act", action: action, description: "Нажатие")])
    }

    @Test func recycledRef() async throws {
        for change in 0..<6 {
            let w = AstraWindow()
            let e = await w.engine()
            _ = try w.captureActiveWindow(maxElements: 300)
            w.state.withLock { s in
                switch change {
                case 0: s.rows = [astraElement(34, "AXGroup", "Удалить")]
                case 1: s.title = "Другая вкладка"
                case 2: s.window = UUID()
                case 3: s.revision = UUID()
                case 4: s.bundle = "com.apple.Safari"
                default: s.rows = [astraElement(34, "AXLink", "Дальше")]
                }
            }
            let outcome = await e.execute(plan: plan(.clickElementRef(34)))
            #expect(outcome.trace.status != .succeeded, "\(change)")
            #expect(w.state.withLock { $0.clicks.isEmpty })
        }
    }

    @Test func replacingLiveTableDuringActionCannotRetarget() throws {
        for focus in [false, true] {
            let window = AstraWindow()
            let hand = AccessibilityHand(snapshotEngine: window)
            _ = try window.captureActiveWindow(maxElements: 300)
            let seen = try #require(window.currentIdentity())
            #expect(throws: HandError.self) {
                try hand.act(ref: 34, expected: seen, focus: focus, onFirstAction: {
                    window.state.withLock {
                        $0.revision = UUID()
                        $0.rows = [astraElement(34, "AXButton", "Удалить")]
                    }
                    _ = try? window.captureActiveWindow(maxElements: 300)
                })
            }
            #expect(window.state.withLock { $0.clicks.isEmpty })
        }
    }

    @Test func staleApproval() async throws {
        for action in [StepAction.clickElementRef(34), .clickElementByName("Удалить", preferredRole: nil),
                       .op(OpCall("ax.click_find", ["query": "Удалить"]))] {
            let w = AstraWindow()
            w.state.withLock { $0.rows = [astraElement(34, "AXButton", "Удалить")] }
            _ = try w.captureActiveWindow(maxElements: 300)
            let asks = Guarded(0)
            let e = await w.engine(AstraDecision { _ in
                asks.withLock { $0 += 1 }
                w.state.withLock { $0.window = UUID(); $0.pid += 1 }
                return true
            })
            let outcome = await e.execute(plan: plan(action))
            #expect(asks.withLock { $0 } == 1)
            #expect(outcome.trace.status != .succeeded)
            #expect(w.state.withLock { $0.clicks.isEmpty })
        }
    }

    @Test func ambiguousAndUnavailableControls() async throws {
        for rows in [[astraElement(1, "AXButton", "Открыть"), astraElement(2, "AXButton", "Открыть")],
                     [astraElement(1, "AXButton", "Открыть", ["disabled"])],
                     [astraElement(1, "AXSecureTextField", "Открыть")]] {
            let w = AstraWindow()
            w.state.withLock { $0.rows = rows }
            let e = await w.engine()
            let out = await e.execute(plan: plan(.clickElementByName("Открыть", preferredRole: nil)))
            #expect(out.trace.status != .succeeded)
            #expect(w.state.withLock { $0.clicks.isEmpty })
        }
    }
}

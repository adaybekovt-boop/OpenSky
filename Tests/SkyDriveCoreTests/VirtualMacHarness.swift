import Foundation
import Testing
@testable import SkyDriveCore

// A pretend Mac for chaos tests (plan §7.2, level 4): fake hands that only write down what they were asked to do,
// an app in front that can change at any moment, permissions that can be taken away, a clock that moves when a test says so.
// Nothing here touches the real system: no windows, no keys, no screenshots, no model, no dialog.

/// Time that moves only when a test moves it.
final class VirtualClock: @unchecked Sendable {
    private let lock = NSLock()
    private var seconds: TimeInterval = 1_000
    var uptime: TimeInterval { lock.withLock { seconds } }
    var now: Date { Date(timeIntervalSince1970: uptime) }
    func advance(by delta: TimeInterval) { lock.withLock { seconds += delta } }
}

/// What a fake hand did, and which app was in front at that moment.
struct HandRecord: Equatable, Sendable {
    let op: String
    let args: [String: String]
    let front: String
}

/// Everything the engine told the interface, in order.
final class EventTape: AgentEventSink, @unchecked Sendable {
    private let lock = NSLock()
    private var _all: [AgentEvent] = []
    var all: [AgentEvent] { lock.withLock { _all } }
    func emit(_ event: AgentEvent) { lock.withLock { _all.append(event) } }

    var phases: [AgentPhase] { all.compactMap { if case .phase(let p) = $0 { return p } else { return nil } } }
    var started: [Int] { all.compactMap { if case .stepStarted(let i, _, _, _) = $0 { return i } else { return nil } } }
    var finished: [(index: Int, ok: Bool)] { all.compactMap { if case .stepFinished(let i, let ok, _) = $0 { return (index: i, ok: ok) } else { return nil } } }
    var permissionCards: [(title: String, reason: String)] {
        all.compactMap { if case .permissionNeeded(let t, let r) = $0 { return (title: t, reason: r) } else { return nil } }
    }

    /// The interface is ready again, and no step was left hanging: every step that began has an end.
    var endsReady: Bool { phases.last == .idle }
    var noHangingSteps: Bool { started.sorted() == finished.map(\.index).sorted() }
}

/// Answers questions from a script and can do something to the Mac right after an answer (the user's hand slipping).
final class ScriptedAnswers: ConfirmationProvider, @unchecked Sendable {
    private let lock = NSLock()
    private var _asked: [ConfirmationRequest] = []
    private let answers: [Bool]
    private let afterAnswer: (@Sendable (Int) -> Void)?
    init(_ answers: [Bool], afterAnswer: (@Sendable (Int) -> Void)? = nil) {
        self.answers = answers
        self.afterAnswer = afterAnswer
    }
    var asked: [ConfirmationRequest] { lock.withLock { _asked } }
    func confirm(_ request: ConfirmationRequest) async -> Bool {
        let n: Int = lock.withLock { _asked.append(request); return _asked.count }
        let answer = answers.isEmpty ? false : answers[min(n, answers.count) - 1]
        afterAnswer?(n)
        return answer
    }
}

/// The pretend Mac.
final class VirtualMac: @unchecked Sendable {
    let clock = VirtualClock()
    let tape = EventTape()
    private let lock = NSLock()
    private var _front: FrontApp
    private var _denied: Set<String> = []
    private var _records: [HandRecord] = []
    private var _performed = 0
    private var _afterStep: (@Sendable (Int, OpCall) -> Void)?
    private var _stepDelay: Duration = .zero
    private var _stepsIgnoreStop = false

    init(front: FrontApp) { _front = front }

    // MARK: the app in front

    var front: FrontApp { lock.withLock { _front } }
    /// The user pressed ⌘Tab, or something else took the front.
    func bringToFront(_ app: FrontApp) { lock.withLock { _front = app } }

    // MARK: permissions

    func isGranted(_ kind: PermissionKind) -> Bool { lock.withLock { !_denied.contains(kind.title) } }
    /// Accessibility taken away in System Settings while a plan runs.
    func revoke(_ kind: PermissionKind) { lock.withLock { _ = _denied.insert(kind.title) } }
    func grant(_ kind: PermissionKind) { lock.withLock { _ = _denied.remove(kind.title) } }

    /// While installed, the engine's own permission check reads this Mac instead of the real one. Call `uninstall` at the end of the test.
    func install() async {
        PermissionCenter.statusOverride = { [weak self] kind in
            guard let self else { return nil }
            return self.isGranted(kind) ? PermissionStatus.granted : PermissionStatus.denied
        }
        await PermissionCenter.shared.resetAsked()
    }
    func uninstall() { PermissionCenter.statusOverride = nil }

    // MARK: the hands

    /// What the hands did, in order.
    var records: [HandRecord] { lock.withLock { _records } }
    /// Runs after each finished step (its position among all steps done on this Mac, from 1): the place to make trouble.
    func afterStep(_ hook: (@Sendable (Int, OpCall) -> Void)?) { lock.withLock { _afterStep = hook } }
    /// Each step takes this long. With `ignoringStop` it does not hear «стоп» until it is done (an app that is slow to answer).
    func stepsTake(_ d: Duration, ignoringStop: Bool = false) { lock.withLock { _stepDelay = d; _stepsIgnoreStop = ignoringStop } }

    fileprivate func settings() -> (delay: Duration, ignoreStop: Bool) { lock.withLock { (_stepDelay, _stepsIgnoreStop) } }
    fileprivate func finish(_ op: OpCall) {
        let (n, hook): (Int, (@Sendable (Int, OpCall) -> Void)?) = lock.withLock {
            _records.append(HandRecord(op: op.name, args: op.args, front: _front.bundleID ?? _front.name))
            _performed += 1
            return (_performed, _afterStep)
        }
        hook?(n, op)
    }

    lazy var hands = VirtualHands(mac: self)

    // MARK: an engine on this Mac

    func makeEngine(confirmation: (any ConfirmationProvider)? = nil, activityGate: UserActivityGate? = nil) async -> ExecutionEngine {
        let engine = ExecutionEngine(traceRecorder: TraceRecorder(logFileURL: nil), registry: OpRegistry(handlers: [hands]), confirmation: confirmation)
        await engine.setFrontAppResolver { [weak self] in self?.front }
        await engine.configure(events: .some(tape))
        if let activityGate { await engine.configure(activityGate: .some(activityGate)) }
        return engine
    }

    /// A gate for the real user's hands that reads this Mac's clock.
    func activityGate(quiet: TimeInterval) -> UserActivityGate {
        UserActivityGate(quiet: quiet, clock: { [clock] in clock.uptime })
    }
}

/// Fake hands for the operations the chaos plans use. They need Accessibility (as the real ones do), write down what they did
/// and which app was in front, and do nothing else.
final class VirtualHands: OperationHandler, @unchecked Sendable {
    let ops = ["text.paste", "keys.press", "msg.send", "vm.step"]
    private unowned let mac: VirtualMac
    init(mac: VirtualMac) { self.mac = mac }

    func tier(of op: OpCall) -> HandTier { .keyEvents }

    func perform(_ op: OpCall, context: ExecContext) async throws -> HandActionResult {
        context.markFirst()
        let (delay, ignoreStop) = mac.settings()
        if delay > .zero {
            if ignoreStop {
                _ = await Task.detached { try? await Task.sleep(for: delay) }.value      // does not hear a stop until it is done
            } else {
                try await Task.sleep(for: delay)
            }
        }
        guard mac.isGranted(.accessibility) else { throw HandError.accessibilityPermissionDenied }
        mac.finish(op)
        return HandActionResult(tier: .keyEvents, summary: "ok \(op.name)")
    }
}

/// A plan of fake steps one after another.
func vmPlan(_ steps: [(id: String, op: OpCall, text: String)], declared: RiskClass? = nil) -> ExecutionPlan {
    let planned = steps.enumerated().map { i, s in
        PlanStep(id: s.id, action: .op(s.op), dependsOn: i > 0 ? [steps[i - 1].id] : [], description: s.text)
    }
    return ExecutionPlan(inputText: "хаос", routeName: "test.chaos", confidence: 1, steps: planned, declaredRisk: declared)
}

let vmTelegram = FrontApp(pid: 501, bundleID: "test.telegram", name: "Telegram")
let vmBrowser = FrontApp(pid: 502, bundleID: "test.browser", name: "Браузер")

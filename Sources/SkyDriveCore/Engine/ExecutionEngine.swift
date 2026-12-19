import Foundation

public struct ExecutionOutcome: Sendable {
    public let trace: CommandTrace
    public let plan: ExecutionPlan?
    public let stepResults: [HandActionResult]
    public let snapshot: WindowSnapshot?

    public init(
        trace: CommandTrace,
        plan: ExecutionPlan?,
        stepResults: [HandActionResult],
        snapshot: WindowSnapshot?
    ) {
        self.trace = trace
        self.plan = plan
        self.stepResults = stepResults
        self.snapshot = snapshot
    }
}

public enum EngineError: Error, LocalizedError, Sendable {
    case routeNotFound(String)
    case cyclicPlan
    case forbidden(String)
    case requiresConfirmation(String)

    public var errorDescription: String? {
        switch self {
        case .routeNotFound(let text):
            return "Команда не распознана локальным роутером: «\(text)» (этап Brain/ИИ отключён)"
        case .cyclicPlan:
            return "Некорректный граф шагов (обнаружен цикл зависимостей)"
        case .forbidden(let reason):
            return "Заблокировано политикой безопасности: \(reason)"
        case .requiresConfirmation(let summary):
            return "Требуется подтверждение «да»: \(summary)"
        }
    }
}

public actor ExecutionEngine {
    public let urlHand: URLWorkspaceHand
    public let scriptHand: ScriptHand
    public let axHand: AccessibilityHand
    public let riskPolicy: RiskPolicy
    public let traceRecorder: TraceRecorder
    public let store: SQLiteStore?

    private var activeTask: Task<Void, Never>?

    public init(
        urlHand: URLWorkspaceHand = URLWorkspaceHand(),
        scriptHand: ScriptHand = ScriptHand(),
        axHand: AccessibilityHand = AccessibilityHand(),
        riskPolicy: RiskPolicy = RiskPolicy(),
        traceRecorder: TraceRecorder = TraceRecorder(),
        store: SQLiteStore? = nil
    ) {
        self.urlHand = urlHand
        self.scriptHand = scriptHand
        self.axHand = axHand
        self.riskPolicy = riskPolicy
        self.traceRecorder = traceRecorder
        self.store = store
    }

    public func stop() {
        activeTask?.cancel()
        activeTask = nil
    }

    /// Executes a text command through Router -> RiskPolicy -> DAG Waves -> Hands, recording Trace at every stage.
    public func execute(text: String, using router: CommandRouter) async -> ExecutionOutcome {
        let session = TraceSession(inputText: text)
        return await routeAndExecute(text: text, session: session, using: router)
    }

    /// Executes a voice-recognized command through the exact same Router -> Engine -> Hands path,
    /// anchoring Trace at `speech_end = 0 ms` with measured VAD pause and ASR latencies.
    public func executeVoice(
        text: String,
        vadPauseMs: Double,
        asrMs: Double,
        interimCount: Int = 0,
        using router: CommandRouter
    ) async -> ExecutionOutcome {
        let session = TraceSession(
            voiceInputText: text,
            vadPauseMs: vadPauseMs,
            asrMs: asrMs,
            interimCount: interimCount
        )
        return await routeAndExecute(text: text, session: session, using: router)
    }

    private func routeAndExecute(text: String, session: TraceSession, using router: CommandRouter) async -> ExecutionOutcome {
        guard let plan = router.route(text) else {
            let err = EngineError.routeNotFound(text)
            let finished = session.finish(status: .failed, error: err.localizedDescription)
            await persist(finished)
            return ExecutionOutcome(trace: finished, plan: nil, stepResults: [], snapshot: nil)
        }

        session.setRoute(name: plan.routeName, handTier: plan.primaryTier)
        session.mark(.planSelected, detail: "\(plan.routeName) (conf=\(String(format: "%.2f", plan.confidence)), steps=\(plan.steps.count))")

        return await execute(plan: plan, session: session)
    }

    /// Executes a pre-built ExecutionPlan as a DAG of parallel waves.
    public func execute(plan: ExecutionPlan, session: TraceSession? = nil) async -> ExecutionOutcome {
        let traceSession = session ?? {
            let s = TraceSession(inputText: plan.inputText)
            s.setRoute(name: plan.routeName, handTier: plan.primaryTier)
            s.mark(.planSelected, detail: plan.routeName)
            return s
        }()

        // Pre-flight risk check on all steps (non-overridable).
        for step in plan.steps {
            let risk = riskPolicy.classify(step.action)
            switch risk {
            case .forbidden:
                let msg: String
                if case .blockedAction(let reason) = step.action {
                    msg = reason
                } else {
                    msg = step.description
                }
                let finished = traceSession.finish(status: .failed, error: EngineError.forbidden(msg).localizedDescription)
                await persist(finished)
                return ExecutionOutcome(trace: finished, plan: plan, stepResults: [], snapshot: nil)
            case .requiresConfirmation:
                let msg: String
                if case .confirmableAction(let summary) = step.action {
                    msg = summary
                } else {
                    msg = step.description
                }
                let finished = traceSession.finish(status: .requiresConfirmation, summary: msg)
                await persist(finished)
                return ExecutionOutcome(trace: finished, plan: plan, stepResults: [], snapshot: nil)
            case .reversible:
                break
            }
        }

        guard let waves = topologicalWaves(plan.steps) else {
            let finished = traceSession.finish(status: .failed, error: EngineError.cyclicPlan.localizedDescription)
            await persist(finished)
            return ExecutionOutcome(trace: finished, plan: plan, stepResults: [], snapshot: nil)
        }

        var collectedResults: [HandActionResult] = []
        var latestSnap: WindowSnapshot?

        do {
            for wave in waves {
                try Task.checkCancellation()
                let waveResults = try await executeWave(wave, session: traceSession)
                collectedResults.append(contentsOf: waveResults)
                for res in waveResults {
                    if let snap = res.snapshot {
                        latestSnap = snap
                    }
                }
            }

            let summary = collectedResults.map(\.summary).joined(separator: "; ")
            if collectedResults.contains(where: \.visibleConfirmed) {
                traceSession.mark(.visibleResult, detail: summary)
            }
            let finished = traceSession.finish(status: .succeeded, summary: summary)
            await persist(finished)
            return ExecutionOutcome(trace: finished, plan: plan, stepResults: collectedResults, snapshot: latestSnap)
        } catch is CancellationError {
            let finished = traceSession.finish(status: .cancelled, error: HandError.cancelled.localizedDescription)
            await persist(finished)
            return ExecutionOutcome(trace: finished, plan: plan, stepResults: collectedResults, snapshot: latestSnap)
        } catch {
            let finished = traceSession.finish(status: .failed, error: error.localizedDescription)
            await persist(finished)
            return ExecutionOutcome(trace: finished, plan: plan, stepResults: collectedResults, snapshot: latestSnap)
        }
    }

    private func executeWave(_ wave: [PlanStep], session: TraceSession) async throws -> [HandActionResult] {
        if wave.count == 1 {
            let res = try await runStep(wave[0], session: session)
            return [res]
        }

        return try await withThrowingTaskGroup(of: (Int, HandActionResult).self) { group in
            for (index, step) in wave.enumerated() {
                group.addTask {
                    let result = try await self.runStep(step, session: session)
                    return (index, result)
                }
            }
            var ordered = Array<HandActionResult?>(repeating: nil, count: wave.count)
            for try await (idx, result) in group {
                ordered[idx] = result
            }
            return ordered.compactMap { $0 }
        }
    }

    private func runStep(_ step: PlanStep, session: TraceSession) async throws -> HandActionResult {
        try Task.checkCancellation()
        let markFirst: @Sendable () -> Void = {
            session.mark(.firstAction, detail: "tier=\(step.action.tier.rawValue) \(step.description)")
        }

        switch step.action {
        case .openApp(let app):
            return try await urlHand.openApp(app, activates: true, onFirstAction: markFirst)

        case .hideApp(let app):
            return try await urlHand.hideApp(app, onFirstAction: markFirst)

        case .openURL(let url, let inApp):
            return try await urlHand.openURL(url, inApp: inApp, activates: true, onFirstAction: markFirst)

        case .runScript(let template):
            return try await scriptHand.execute(template, onFirstAction: markFirst)

        case .captureWindowSnapshot(let maxElements):
            let res = try axHand.captureActiveWindow(maxElements: maxElements, onFirstAction: markFirst)
            if let snap = res.snapshot {
                session.mark(
                    .snapshotCollected,
                    detail: "engine=\(snap.engineName) elements=\(snap.elements.count) visited=\(snap.visitedNodeCount) duration=\(String(format: "%.2f", snap.durationMs))ms"
                )
            }
            return res

        case .clickElementRef(let ref):
            return try axHand.click(ref: ref, onFirstAction: markFirst)

        case .clickElementByName(let query, let preferredRole):
            return try axHand.clickByName(query, preferredRole: preferredRole, onFirstAction: markFirst)

        case .blockedAction(let reason):
            throw EngineError.forbidden(reason)

        case .confirmableAction(let summary):
            throw EngineError.requiresConfirmation(summary)
        }
    }

    private func topologicalWaves(_ steps: [PlanStep]) -> [[PlanStep]]? {
        var remaining = steps
        var completedIDs = Set<String>()
        let allIDs = Set(steps.map(\.id))
        var waves: [[PlanStep]] = []

        while !remaining.isEmpty {
            let ready = remaining.filter { step in
                step.dependsOn.allSatisfy { dep in !allIDs.contains(dep) || completedIDs.contains(dep) }
            }
            if ready.isEmpty {
                return nil // cycle detected
            }
            waves.append(ready)
            let readyIDs = Set(ready.map(\.id))
            completedIDs.formUnion(readyIDs)
            remaining.removeAll { readyIDs.contains($0.id) }
        }
        return waves
    }

    private func persist(_ trace: CommandTrace) async {
        await traceRecorder.record(trace)
        if let store {
            try? await store.recordTrace(trace)
        }
    }
}

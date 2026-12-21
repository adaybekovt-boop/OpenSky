import ApplicationServices
import AppKit
import Foundation

public struct ExecutionOutcome: Sendable {
    public let trace: CommandTrace
    public let plan: ExecutionPlan?
    public let stepResults: [HandActionResult]
    public let snapshot: WindowSnapshot?
    /// Text for the panel: the last step's reply, or the plan's `say`.
    public let reply: String?

    public init(
        trace: CommandTrace,
        plan: ExecutionPlan?,
        stepResults: [HandActionResult],
        snapshot: WindowSnapshot?,
        reply: String? = nil
    ) {
        self.trace = trace
        self.plan = plan
        self.stepResults = stepResults
        self.snapshot = snapshot
        self.reply = reply
    }
}

public enum EngineError: Error, LocalizedError, Sendable {
    case routeNotFound(String)
    case cyclicPlan
    case forbidden(String)
    case requiresConfirmation(String)
    case declined(String)
    case refused(String)

    public var errorDescription: String? {
        switch self {
        case .routeNotFound(let text):
            return "Не понял команду «\(text)». Подключите модель — тогда разберу."
        case .cyclicPlan:
            return "Некорректный граф шагов (обнаружен цикл зависимостей)"
        case .forbidden(let reason):
            return "Заблокировано политикой безопасности: \(reason)"
        case .requiresConfirmation(let summary):
            return "Требуется подтверждение «да»: \(summary)"
        case .declined(let summary):
            return "Не подтверждено: \(summary)"
        case .refused(let why):
            return why
        }
    }
}

/// What happened to one streamed step, as told back to whoever produced it (the model).
public enum StepOutcome: Sendable {
    case done(HandActionResult)
    case failed(String)
    /// Needs the user's «да» and the user said no, or nobody was there to ask.
    case declined(String)
    case skipped(String)
    case cancelled

    public var isOK: Bool { if case .done = self { return true } else { return false } }
}

/// Completion board for steps that arrive over time: a step waits here for the steps it depends on.
actor StepBoard {
    private var finished: [String: Bool] = [:]
    private var waiters: [(ids: Set<String>, cont: CheckedContinuation<Bool, Never>)] = []

    func complete(_ id: String, ok: Bool) {
        finished[id] = ok
        var still: [(ids: Set<String>, cont: CheckedContinuation<Bool, Never>)] = []
        for w in waiters {
            if let verdict = verdict(w.ids) { w.cont.resume(returning: verdict) } else { still.append(w) }
        }
        waiters = still
    }

    /// true when every dependency finished well; false when any failed. Unknown ids count as already done.
    func wait(for ids: [String], known: Set<String>) async -> Bool {
        let relevant = Set(ids).intersection(known)
        if relevant.isEmpty { return true }
        if let v = verdict(relevant) { return v }
        return await withCheckedContinuation { cont in waiters.append((relevant, cont)) }
    }

    func releaseAll() {
        for w in waiters { w.cont.resume(returning: false) }
        waiters = []
    }

    private func verdict(_ ids: Set<String>) -> Bool? {
        var allDone = true
        for id in ids {
            guard let ok = finished[id] else { allDone = false; continue }
            if !ok { return false }
        }
        return allDone ? true : nil
    }
}

public actor ExecutionEngine {
    public let urlHand: URLWorkspaceHand
    public let scriptHand: ScriptHand
    public let axHand: AccessibilityHand
    public let riskPolicy: RiskPolicy
    public let traceRecorder: TraceRecorder
    public let store: SQLiteStore?
    public let registry: OpRegistry
    /// The last minutes of the conversation and the texts written in it; the model sees them with every request.
    nonisolated public let conversation = ConversationMemory()
    /// «Отмени» / «верни как было»: what the last reversible commands changed, and how to put it back.
    nonisolated public let undo = UndoCenter()

    // Per-run safety state. Runs are serialized by the run slot, so one set is enough.
    /// Everything the user said «да» to in this run (see ConsentScope): a step outside it is asked about again.
    private var runConsent = ConsentScope()
    /// What this run read from third-party places (Untrusted Context Firewall).
    private var runTaint = TaintState()
    /// Inverse ops of the steps that finished well, in order (UndoCenter).
    private var runUndo: [UndoRecord] = []
    /// The run takes back an earlier command: its own steps are not recorded for undo.
    private var runIsUndo = false
    /// Steps of a library command the model ran, approved together by its `agent.consent` gate.
    private var runApprovedSteps: Set<String> = []
    /// Tests put a fake front app here; nil ⇒ the real one (and none at all while the hands are intercepted).
    private var frontResolver: (@Sendable () -> FrontApp?)?
    public func setFrontAppResolver(_ r: (@Sendable () -> FrontApp?)?) { frontResolver = r }

    private func front() -> FrontApp? {
        if let frontResolver { return frontResolver() }
        guard urlHand.interceptor == nil else { return nil }
        return SensitiveWindowShield.systemFrontApp()
    }

    /// Why the window in front is off limits for this step (password managers, system password sheets), or nil.
    private func shieldRefusal(for action: StepAction) -> String? {
        guard SensitiveWindowShield.guards(action) else { return nil }
        if let frontResolver {
            let f = frontResolver()
            return SensitiveWindowShield.reason(bundleID: f?.bundleID, appName: f?.name)
        }
        guard urlHand.interceptor == nil else { return nil }
        return SensitiveWindowShield.frontRefusal()
    }

    private func resetRunState(isUndo: Bool, untrusted: [String] = []) {
        runConsent = ConsentScope()
        runTaint = TaintState(sources: untrusted)
        runUndo = []
        runIsUndo = isUndo
        runApprovedSteps = []
        runAnchor = front()
    }

    /// The app this command was given over; a step of the command's own that brings another one forward moves it.
    private var runAnchor: FrontApp?

    public private(set) var catalog: AppCatalog
    public private(set) var tables: LibraryTables
    public private(set) var confirmation: (any ConfirmationProvider)?
    public private(set) var events: (any AgentEventSink)?
    public private(set) var runOptions: RunOptions
    public private(set) var activityGate: UserActivityGate?
    public private(set) var stepLog: StepLog?
    public private(set) var lastPlan: ExecutionPlan?
    public var onModelSpeedChanged: (@Sendable (ModelSpeed) -> Void)?
    /// Set by the app only: the agent pointer flies to each step before it runs («Показывать действия»).
    public private(set) var presenter: StepPresenter?
    public func setPresenter(_ p: StepPresenter?) { presenter = p }
    /// Visible steps need a real screen: never in tests (interceptor), never in a dry run.
    private var visibleActions: StepPresenter? {
        guard let presenter, ShowActions.stored, !runOptions.dryRun, urlHand.interceptor == nil else { return nil }
        return presenter
    }

    private var activeTask: Task<ExecutionOutcome, Never>?
    private var activeSession: TraceSession?
    private var stopRequested = false
    /// Counts every stop; whoever started waiting before a stop must not carry on after it (a recognised phrase, a queued run).
    public private(set) var stopEpoch = 0
    private var runBusy = false
    private var runWaiters: [CheckedContinuation<Void, Never>] = []
    /// The speculative step in flight (never a run: it holds no run slot). Stop cancels it.
    private var speculationTask: Task<SpeculativeRecord?, Never>?
    /// Results speculation already has for the current run, by step key: those steps are not repeated.
    private var reusable: [String: SpeculativeRecord] = [:]
    /// The gate of the phrase now speculating; a real run revokes it.
    private var speculationGate: SpeculationGate?

    /// One run at a time. A newer command replaces the running one: the old one is cancelled and finishes first.
    /// Returns false when «Стоп» came while this run waited in line: it must not start (the caller releases the slot).
    private func acquireRunSlot() async -> Bool {
        let epoch = stopEpoch
        if runBusy {
            activeTask?.cancel()
            await withCheckedContinuation { runWaiters.append($0) }   // the slot is handed over, `runBusy` stays true
        } else {
            runBusy = true
        }
        return epoch == stopEpoch && !Task.isCancelled
    }

    /// The slot plus revoking the phrase still speculating. A stop during either wait wins: the run must not start.
    private func claimRun() async -> Bool {
        let epoch = stopEpoch
        guard await acquireRunSlot() else { return false }
        await revokeSpeculation()
        return epoch == stopEpoch && !Task.isCancelled
    }

    /// A queued run that a stop overtook: it gives the slot on and ends as cancelled without touching anything.
    private func dropStale(_ session: TraceSession, plan: ExecutionPlan?) async -> ExecutionOutcome {
        releaseRunSlot()
        session.mark(.stopRequested, detail: "stopped while queued")
        return await finish(session, plan: plan, status: .cancelled, error: HandError.cancelled.localizedDescription)
    }

    private func releaseRunSlot() {
        if runWaiters.isEmpty { runBusy = false } else { runWaiters.removeFirst().resume() }
    }

    public init(
        urlHand: URLWorkspaceHand = URLWorkspaceHand(),
        scriptHand: ScriptHand = ScriptHand(),
        axHand: AccessibilityHand = AccessibilityHand(),
        riskPolicy: RiskPolicy = RiskPolicy(),
        traceRecorder: TraceRecorder = TraceRecorder(),
        store: SQLiteStore? = nil,
        catalog: AppCatalog = AppCatalog(entries: []),
        tables: LibraryTables = .empty,
        registry: OpRegistry = .standard,
        confirmation: (any ConfirmationProvider)? = nil,
        stepLog: StepLog? = nil
    ) {
        self.confirmation = confirmation
        self.stepLog = stepLog
        self.urlHand = urlHand
        self.scriptHand = scriptHand
        self.axHand = axHand
        self.riskPolicy = riskPolicy
        self.traceRecorder = traceRecorder
        self.store = store
        self.catalog = catalog
        self.tables = tables
        self.registry = registry
        self.runOptions = RunOptions()
    }

    // MARK: configuration

    public func configure(
        catalog: AppCatalog? = nil,
        tables: LibraryTables? = nil,
        confirmation: (any ConfirmationProvider)?? = nil,
        events: (any AgentEventSink)?? = nil,
        options: RunOptions? = nil,
        activityGate: UserActivityGate?? = nil,
        stepLog: StepLog?? = nil
    ) {
        if let stepLog { self.stepLog = stepLog }
        if let activityGate { self.activityGate = activityGate }
        if let catalog { self.catalog = catalog }
        if let tables { self.tables = tables }
        if let confirmation { self.confirmation = confirmation }
        if let events { self.events = events }
        if let options { self.runOptions = options }
    }

    public func setOptions(_ options: RunOptions) { runOptions = options }

    public func setModeHandler(_ handler: (@Sendable (ModelSpeed) -> Void)?) { onModelSpeedChanged = handler }

    /// Instant stop: no new step starts after this returns, the running one is cancelled.
    public func stop() {
        stopRequested = true
        stopEpoch += 1
        activeSession?.mark(.stopRequested)
        activeTask?.cancel()
        speculationTask?.cancel()
        events?.emit(.stopped)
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
            return await finishUnmatched(text: text, session: session)
        }

        session.setRoute(name: plan.routeName, handTier: plan.primaryTier)
        session.mark(.planSelected, detail: "\(plan.routeName) (conf=\(String(format: "%.2f", plan.confidence)), steps=\(plan.steps.count))")

        return await execute(plan: plan, session: session)
    }

    func finishUnmatched(text: String, session: TraceSession) async -> ExecutionOutcome {
        let err = EngineError.routeNotFound(text)
        let finished = session.finish(status: .failed, error: err.localizedDescription)
        await persist(finished)
        return ExecutionOutcome(trace: finished, plan: nil, stepResults: [], snapshot: nil)
    }

    /// A phrase the speaker took back is recorded as cancelled, not as «not recognised».
    public func finishAborted(session: TraceSession) async -> ExecutionOutcome {
        let finished = session.finish(status: .cancelled, summary: "Команда отменена")
        await persist(finished)
        return ExecutionOutcome(trace: finished, plan: nil, stepResults: [], snapshot: nil)
    }

    /// Executes a pre-built ExecutionPlan as a DAG of parallel waves.
    /// `reusing`: steps speculation already did while the user was speaking (see `SkyDriveRuntime.run`).
    public func execute(plan: ExecutionPlan, session: TraceSession? = nil, reusing: [SpeculativeRecord] = []) async -> ExecutionOutcome {
        await executePrepared(plan: plan, session: session, reusing: reusing, training: nil)
    }

    /// A spoken correction may replace one interrupted task, never a later stop.
    /// No model fallback, even if the local step fails.
    func executeRedirect(_ plan: ExecutionPlan, afterStop epoch: Int, vadMs: Double, asrMs: Double) async -> ExecutionOutcome? {
        guard epoch == stopEpoch, !Task.isCancelled, plan.steps.count == 1,
              let step = plan.steps.first, riskPolicy.classify(step.action) == .reversible else { return nil }
        let trace = TraceSession(voiceInputText: plan.inputText, vadPauseMs: vadMs, asrMs: asrMs)
        trace.setRoute(name: plan.routeName, handTier: plan.primaryTier)
        trace.mark(.planSelected, detail: plan.routeName)
        return await execute(plan: plan, session: trace)
    }

    /// Only the direct voice/text parser can construct a proposal. Neither a model tool nor a library
    /// command can access this path. It shares cancellation and the run slot with ordinary execution.
    func teach(_ proposal: VoiceRoutines.Proposal, session: TraceSession) async -> ExecutionOutcome {
        let plan = EverydaySpeech.plan(session.inputText, "dialogue.teach", OpCall("say", ["text": proposal.question.action]), "Обучение")
        session.setRoute(name: plan.routeName, handTier: plan.primaryTier)
        session.mark(.planSelected, detail: plan.routeName)
        return await executePrepared(plan: plan, session: session, reusing: [], training: proposal)
    }

    private func saveRoutine(_ proposal: VoiceRoutines.Proposal, plan: ExecutionPlan, session: TraceSession, dry: Bool) async -> ExecutionOutcome {
        if dry {
            events?.emit(.planPreview([proposal.question.action] + proposal.captions))
            return await finish(session, plan: plan, status: .succeeded, summary: "Пробный запуск. Сценарий не записан.")
        }
        guard confirmation != nil else {
            return await finish(session, plan: plan, status: .requiresConfirmation, summary: proposal.question.action)
        }
        let decision = await askDecision(proposal.question, session: session, explicit: true)
        guard decision.approved, !stopRequested, !Task.isCancelled,
              proposal.candidate.steps.indices.contains(where: { !decision.excluded.contains($0) }) else {
            return await finish(session, plan: plan, status: .cancelled, summary: "Сценарий не сохранён")
        }
        do {
            let r = try proposal.save(excluding: decision.excluded)
            let line = "Запомнил «\(r.phrase)». Для запуска скажи «\(r.phrase)»."
            var answer = HandActionResult(tier: .urlAndWorkspace, summary: line, reply: line)
            answer.keepNote = true
            return await finish(session, plan: plan, status: .succeeded, summary: line, results: [answer])
        } catch {
            return await finish(session, plan: plan, status: .failed, error: "Не удалось сохранить сценарий. \(error.localizedDescription)")
        }
    }

    private func executePrepared(plan: ExecutionPlan, session: TraceSession?, reusing: [SpeculativeRecord],
                                 training: VoiceRoutines.Proposal?) async -> ExecutionOutcome {
        let traceSession = session ?? {
            let s = TraceSession(inputText: plan.inputText)
            s.setRoute(name: plan.routeName, handTier: plan.primaryTier)
            s.mark(.planSelected, detail: plan.routeName)
            return s
        }()
        guard await claimRun() else { return await dropStale(traceSession, plan: plan) }
        traceSession.setSource(plan.source)
        stopRequested = false
        resetRunState(isUndo: plan.routeName == Self.undoRoute)
        lastPlan = plan
        activeSession = traceSession
        reusable = Dictionary(reusing.map { (Self.reuseKey($0.kind), $0) }, uniquingKeysWith: { _, b in b })
        let options = runOptions
        let task = Task {
            if let training {
                return await self.saveRoutine(training, plan: plan, session: traceSession, dry: options.dryRun)
            }
            return await self.run(plan: plan, session: traceSession, options: options)
        }
        activeTask = task
        let outcome = await withTaskCancellationHandler { await task.value } onCancel: { task.cancel() }
        activeTask = nil
        activeSession = nil
        reusable = [:]
        releaseRunSlot()
        let wasDryRun = options.dryRun
        let isMeta = training != nil || plan.routeName == Self.undoRoute || plan.steps.contains { step in
            if case .op(let c) = step.action { return ["agent.repeat", "agent.stop", "agent.help", "reply"].contains(c.name) }
            return false
        }
        if outcome.trace.status == .succeeded, !isMeta, !wasDryRun { repeatablePlan = plan }
        events?.emit(.phase(.idle))
        return outcome
    }

    private static func isLocalAnswer(_ plan: ExecutionPlan?) -> Bool {
        guard let plan, plan.source != .model, plan.steps.count == 1, case .op(let op) = plan.steps[0].action else { return false }
        switch op.name {
        case "calc.eval", "convert.unit", "random.roll", "time.in_city", "timer.status", "info.get",
             "vol.get", "bright.get", "appearance.get", "media.now_playing", "wifi.status", "display.count",
             "app.frontmost", "sys.diagnose":
            return true
        default: return false
        }
    }

    private func finish(
        _ session: TraceSession, plan: ExecutionPlan?, status: TraceStatus, summary: String? = nil, error: String? = nil,
        results: [HandActionResult] = [], snapshot: WindowSnapshot? = nil
    ) async -> ExecutionOutcome {
        let trace = session.finish(status: status, summary: summary, error: error)
        await persist(trace)
        // What finished well can be taken back as one command, even when a later step failed.
        if !runUndo.isEmpty, !runIsUndo, !runOptions.dryRun {
            let entry = undo.record(steps: runUndo, continuingLevel: plan?.routeName == "followup.level")
            events?.emit(.undoAvailable(entry?.title))
        }
        runUndo = []
        let answered = results.last(where: { $0.reply != nil })
        let reply = answered?.reply ?? (status == .succeeded ? plan?.say : nil)
        if let reply, let pin = answered?.pin {
            // The model said what it did or why it could not: that stays on screen even when a step before it failed.
            events?.emit(.sticker(text: reply, near: pin.near))
        } else if let reply, status == .succeeded, answered?.keepNote == true || Self.isLocalAnswer(plan) {
            // Show explicit questions, without exposing an intermediate tool result or clipboard contents.
            events?.emit(.reply(reply))
        }
        let outcome = ExecutionOutcome(trace: trace, plan: plan, stepResults: results, snapshot: snapshot, reply: reply)
        // On-device reads can contain private text. Never put a screen excerpt into
        // a later provider prompt, a saved artifact or the learned entity dictionary.
        let sceneRead = plan?.routeName.hasPrefix("scene.") == true
        if !runOptions.dryRun && !sceneRead { conversation.record(outcome) }
        // Learning from repeats only on the real Mac, never in tests that intercept the hands.
        if !runOptions.dryRun, !sceneRead, urlHand.interceptor == nil { EntityDictionary.shared.observe(outcome, catalog: catalog) }
        return outcome
    }

    private func run(plan: ExecutionPlan, session traceSession: TraceSession, options: RunOptions) async -> ExecutionOutcome {
        // Pre-flight risk check on all steps (non-overridable): the table decides, data may only raise.
        var needsConfirmation = plan.declaredRisk == .requiresConfirmation
        if plan.declaredRisk == .forbidden {
            return await finish(traceSession, plan: plan, status: .failed, error: EngineError.forbidden(plan.routeName).localizedDescription)
        }
        for step in plan.steps {
            switch riskPolicy.classify(step.action) {
            case .forbidden:
                let msg: String
                if case .blockedAction(let reason) = step.action { msg = reason } else { msg = step.description }
                return await finish(traceSession, plan: plan, status: .failed, error: EngineError.forbidden(msg).localizedDescription)
            case .requiresConfirmation:
                if case .confirmableAction(let summary) = step.action {
                    // The router recognised a risky intent it has no way to carry out: report, never run.
                    return await finish(traceSession, plan: plan, status: .requiresConfirmation, summary: summary)
                }
                needsConfirmation = true
            case .reversible:
                break
            }
        }

        guard let waves = topologicalWaves(plan.steps) else {
            return await finish(traceSession, plan: plan, status: .failed, error: EngineError.cyclicPlan.localizedDescription)
        }

        if options.dryRun {
            let lines = plan.steps.enumerated().map { i, st in
                let r = riskPolicy.classify(st.action)
                return "\(i + 1). \(st.description)" + (r == .requiresConfirmation ? " (нужно «да»)" : "")
            }
            events?.emit(.planPreview(lines))
            for st in plan.steps { await logStep(st, session: traceSession, result: "dry_run", summary: st.description, ms: 0, dryRun: true) }
            return await finish(traceSession, plan: plan, status: .succeeded, summary: "Пробный запуск: " + lines.joined(separator: "; "))
        }

        events?.emit(.phase(.acting))
        // Every risky step goes on one card, each with its target; the «да» covers exactly those steps (ConsentScope).
        let (items, scope) = consentPlan(plan, declared: plan.declaredRisk == .requiresConfirmation)
        if needsConfirmation || !items.isEmpty {
            let gated = plan.steps.first(where: { st in items.contains { $0.stepID == st.id } }) ?? plan.steps.last
            guard confirmation != nil else {
                if let gated { await logStep(gated, session: traceSession, result: "needs_yes", summary: gated.description, ms: 0) }
                return await finish(traceSession, plan: plan, status: .requiresConfirmation, summary: plan.steps.last?.description ?? plan.routeName)
            }
            let card = ConsentCard.text(for: items, fallback: plan.steps.last?.description ?? plan.routeName)
            let request = ConfirmationRequest(action: card.action, recipient: card.recipient, items: card.items)
            if !(await askConfirmation(request, session: traceSession, scope: scope)) {
                if let gated { await logStep(gated, session: traceSession, result: "declined", summary: gated.description, ms: 0) }
                return await finish(traceSession, plan: plan, status: .cancelled, summary: EngineError.declined(request.oneLine).localizedDescription)
            }
            runConsent.formUnion(scope)
        }

        var collectedResults: [HandActionResult] = []
        var latestSnap: WindowSnapshot?
        // Two steps with one id (a model that repeats an id) must not stop the process: the first keeps the place.
        let indexOf = Dictionary(plan.steps.enumerated().map { ($1.id, $0) }, uniquingKeysWith: { first, _ in first })

        do {
            for wave in waves {
                try checkStop()
                let waveResults = try await executeWave(wave, total: plan.steps.count, indexOf: indexOf, session: traceSession)
                collectedResults.append(contentsOf: waveResults)
                for res in waveResults { if let snap = res.snapshot { latestSnap = snap } }
            }

            let summary = collectedResults.map(\.summary).joined(separator: "; ")
            return await finish(traceSession, plan: plan, status: .succeeded, summary: summary, results: collectedResults, snapshot: latestSnap)
        } catch is CancellationError {
            return await finish(traceSession, plan: plan, status: .cancelled, error: HandError.cancelled.localizedDescription, results: collectedResults, snapshot: latestSnap)
        } catch EngineError.requiresConfirmation(let s) {
            return await finish(traceSession, plan: plan, status: .requiresConfirmation, summary: s, results: collectedResults, snapshot: latestSnap)
        } catch EngineError.declined(let s) {
            return await finish(traceSession, plan: plan, status: .cancelled, summary: EngineError.declined(s).localizedDescription, results: collectedResults, snapshot: latestSnap)
        } catch {
            if stopRequested || Task.isCancelled {
                return await finish(traceSession, plan: plan, status: .cancelled, error: HandError.cancelled.localizedDescription, results: collectedResults, snapshot: latestSnap)
            }
            return await finish(traceSession, plan: plan, status: .failed, error: error.localizedDescription, results: collectedResults, snapshot: latestSnap)
        }
    }

    // MARK: streaming execution (steps arrive while the model is still talking)

    /// Runs steps as they arrive: a step starts the moment its dependencies are done, independent steps run side by side.
    /// `onResult` reports each step's outcome so the producer can answer the model's tool calls.
    public func executeStreaming(
        text: String,
        session: TraceSession,
        steps: AsyncThrowingStream<PlanStep, Error>,
        untrusted: [String] = [],
        screenQuestion: Bool = false,
        onResult: @escaping @Sendable (String, StepOutcome) -> Void
    ) async -> ExecutionOutcome {
        guard await claimRun() else { return await dropStale(session, plan: nil) }
        session.setSource(.model)
        stopRequested = false
        resetRunState(isUndo: false, untrusted: untrusted)
        activeSession = session
        let options = runOptions
        let route = screenQuestion ? "scene.answer" : "model"
        let task = Task { await self.runStreaming(text: text, session: session, steps: steps, options: options, route: route, onResult: onResult) }
        activeTask = task
        let outcome = await withTaskCancellationHandler { await task.value } onCancel: { task.cancel() }
        activeTask = nil
        activeSession = nil
        releaseRunSlot()
        events?.emit(.phase(.idle))
        return outcome
    }

    private struct StreamReport: Sendable {
        let step: PlanStep
        let outcome: StepOutcome
    }

    private func runStreaming(
        text: String, session: TraceSession, steps: AsyncThrowingStream<PlanStep, Error>, options: RunOptions,
        route: String, onResult: @escaping @Sendable (String, StepOutcome) -> Void
    ) async -> ExecutionOutcome {
        let board = StepBoard()
        var arrived: [PlanStep] = []
        var reports: [StreamReport] = []
        var streamError: Error?
        var preview: [String] = []
        var knownIDs = Set<String>()

        await withTaskGroup(of: StreamReport.self) { group in
            do {
                for try await step in steps {
                    try checkStop()
                    if arrived.isEmpty {
                        session.setRoute(name: route, handTier: step.action.tier.rawValue)
                        session.mark(.planSelected, detail: "model first step: \(step.description)")
                        events?.emit(.phase(.acting))
                    }
                    let index = arrived.count
                    arrived.append(step)
                    knownIDs.insert(step.id)
                    let known = knownIDs

                    if riskPolicy.classify(step.action) == .forbidden {
                        let why: String
                        if case .blockedAction(let reason) = step.action { why = reason } else { why = step.description }
                        let o = StepOutcome.failed(EngineError.forbidden(why).localizedDescription)
                        await board.complete(step.id, ok: false)
                        onResult(step.id, o)
                        reports.append(StreamReport(step: step, outcome: o))
                        continue
                    }
                    if options.dryRun {
                        preview.append("\(index + 1). \(step.description)" + (riskPolicy.classify(step.action) == .requiresConfirmation ? " (нужно «да»)" : ""))
                        let r = HandActionResult(tier: step.action.tier, summary: "Пробный запуск: \(step.description)")
                        await board.complete(step.id, ok: true)
                        onResult(step.id, .done(r))
                        reports.append(StreamReport(step: step, outcome: .done(r)))
                        continue
                    }
                    group.addTask { [self] in
                        let depsOK = await board.wait(for: step.dependsOn, known: known)
                        if !depsOK {
                            await board.complete(step.id, ok: false)
                            let o = StepOutcome.skipped("шаг пропущен: предыдущий не выполнен")
                            onResult(step.id, o)
                            return StreamReport(step: step, outcome: o)
                        }
                        do {
                            let r = try await self.runStep(step, index: index, total: index + 1, session: session)
                            // Several equal matches: nothing was pressed or focused, so the steps waiting on it (the
                            // paste of focus_and_paste, keys typed after a click) must not act on whatever has focus.
                            await board.complete(step.id, ok: !Self.leftChoiceOpen(r))
                            onResult(step.id, .done(r))
                            return StreamReport(step: step, outcome: .done(r))
                        } catch {
                            await board.complete(step.id, ok: false)
                            let o: StepOutcome
                            if error is CancellationError { o = .cancelled }
                            else if case EngineError.declined(let s) = error { o = .declined(EngineError.declined(s).localizedDescription) }
                            else if case EngineError.requiresConfirmation(let s) = error { o = .declined(EngineError.requiresConfirmation(s).localizedDescription) }
                            else { o = .failed(error.localizedDescription) }
                            onResult(step.id, o)
                            return StreamReport(step: step, outcome: o)
                        }
                    }
                }
            } catch {
                streamError = error
            }
            if stopRequested || Task.isCancelled { group.cancelAll(); await board.releaseAll() }
            for await rep in group { reports.append(rep) }
        }

        let plan = ExecutionPlan(inputText: text, routeName: route, confidence: 1.0, steps: arrived, source: .model)
        let results: [HandActionResult] = reports.compactMap { if case .done(let r) = $0.outcome { return r } else { return nil } }
        if options.dryRun, !preview.isEmpty {
            events?.emit(.planPreview(preview))
            return await finish(session, plan: plan, status: .succeeded, summary: "Пробный запуск: " + preview.joined(separator: "; "))
        }
        if stopRequested || Task.isCancelled {
            return await finish(session, plan: plan, status: .cancelled, error: HandError.cancelled.localizedDescription, results: results)
        }
        let failures = reports.compactMap { r -> String? in if case .failed(let m) = r.outcome { return m } else { return nil } }
        let declined = reports.compactMap { r -> String? in if case .declined(let m) = r.outcome { return m } else { return nil } }
        if let f = failures.first {
            return await finish(session, plan: plan, status: .failed, error: f, results: results)
        }
        if let d = declined.first {
            return await finish(session, plan: plan, status: .cancelled, summary: d, results: results)
        }
        if let e = streamError, !(e is CancellationError) {
            return await finish(session, plan: plan, status: .failed, error: e.localizedDescription, results: results)
        }
        let summary = results.map(\.summary).joined(separator: "; ")
        return await finish(session, plan: plan, status: .succeeded, summary: summary, results: results, snapshot: results.compactMap(\.snapshot).last)
    }

    // MARK: step log and permissions

    private func logStep(_ step: PlanStep, session: TraceSession, result: String, summary: String, ms: Double, dryRun: Bool = false) async {
        guard let stepLog else { return }
        let (op, args) = Self.describe(step.action)
        await stepLog.record(StepRecord(
            session: session.id.uuidString,
            phrase: StepRecord.safeText(session.inputText, op: op),
            route: session.routeName,
            tier: step.action.tier.rawValue,
            step: StepRecord.safeText(step.description, op: op),
            op: op,
            args: StepRecord.sanitized(args),
            risk: riskPolicy.classify(step.action).rawValue,
            result: result,
            summary: StepRecord.safeText(summary, op: op),
            ms: ms,
            dryRun: dryRun))
    }

    static func describe(_ a: StepAction) -> (String, [String: String]) {
        switch a {
        case .op(let c): return (c.name, c.args)
        case .openApp(let app): return ("app.open", ["app": app.bundleID])
        case .hideApp(let app): return ("app.hide", ["app": app.bundleID])
        case .openURL(let u, let app): return ("url.open", ["url": u.absoluteString, "app": app?.bundleID ?? ""])
        case .runScript: return ("script.run", [:])
        case .captureWindowSnapshot: return ("ax.snapshot", [:])
        case .clickElementRef(let r): return ("ax.click_ref", ["ref": "\(r)"])
        case .clickElementByName(let n, let role): return ("ax.click_name", ["name": n, "role": role ?? ""])
        case .blockedAction(let why): return ("blocked", ["reason": why])
        case .confirmableAction(let s): return ("confirmable", ["summary": s])
        }
    }

    /// A step stopped because macOS has not been asked yet: ask now, one permission at a time, once. The step still fails honestly.
    private func askForPermissionIfNeeded(_ error: Error, step: PlanStep) async {
        guard let he = error as? HandError else { return }
        switch he {
        case .accessibilityPermissionDenied:
            await PermissionCenter.shared.ensure(.accessibility, reason: step.description, events: events)
        case .permissionRequired(let what):
            let l = what.lowercased()
            if l.contains("запись экрана") { await PermissionCenter.shared.ensure(.screenRecording, reason: step.description, events: events) }
            else if l.contains("универсальный") { await PermissionCenter.shared.ensure(.accessibility, reason: step.description, events: events) }
        default: break
        }
    }

    private func checkStop() throws {
        if stopRequested || Task.isCancelled { throw CancellationError() }
    }

    private func askConfirmation(_ request: ConfirmationRequest, session: TraceSession, scope: ConsentScope? = nil) async -> Bool {
        await askDecision(request, session: session, scope: scope).approved
    }

    /// The question, and with it the items the person unticked on a list of tabs or windows.
    private func askDecision(_ request: ConfirmationRequest, session: TraceSession, scope: ConsentScope? = nil, explicit: Bool = false) async -> ConfirmationDecision {
        guard let provider = confirmation else { return ConfirmationDecision(approved: false) }
        // «Без подтверждений»: no card, no waiting; the step goes on at once and the log still says what was approved.
        if !explicit, AutoConfirm.enabled, !stopRequested {
            session.mark(.confirmationResult, detail: "auto-yes: " + request.oneLine)
            let safe = StepRecord.safeText(request.oneLine, op: session.routeName)
            await stepLog?.record(StepRecord(session: session.id.uuidString, phrase: StepRecord.safeText(session.inputText, op: session.routeName), route: session.routeName, tier: 0,
                                             step: safe, op: "confirm", args: [:], risk: "requires_confirmation",
                                             result: "auto", summary: safe, ms: 0))
            return ConfirmationDecision(approved: true)
        }
        // The trace keeps what the «да» is bound to as fingerprints only, never the arguments.
        let bound = scope.map { " consent=\($0.digests.joined(separator: ","))" } ?? ""
        session.mark(.confirmationAsked, detail: request.oneLine + bound)
        events?.emit(.phase(.awaitingConfirmation))
        events?.emit(.confirmation(request))
        let decision = await provider.decide(request)
        let ok = decision.approved
        session.mark(.confirmationResult, detail: ok ? (decision.excluded.isEmpty ? "yes" : "yes, \(decision.excluded.count) unticked") : "no")
        let safeConfirm = StepRecord.safeText(request.oneLine, op: session.routeName)
        await stepLog?.record(StepRecord(session: session.id.uuidString, phrase: StepRecord.safeText(session.inputText, op: session.routeName), route: session.routeName, tier: 0,
                                         step: safeConfirm, op: "confirm", args: [:], risk: "requires_confirmation",
                                         result: ok ? "yes" : "no", summary: safeConfirm, ms: 0))
        events?.emit(.phase(.acting))
        return ConfirmationDecision(approved: ok && !stopRequested, excluded: ok ? decision.excluded : [])
    }

    private func executeWave(
        _ wave: [PlanStep], total: Int, indexOf: [String: Int], session: TraceSession
    ) async throws -> [HandActionResult] {
        if wave.count == 1 {
            let res = try await runStep(wave[0], index: indexOf[wave[0].id] ?? 0, total: total, session: session)
            return [res]
        }

        return try await withThrowingTaskGroup(of: (Int, HandActionResult).self) { group in
            for (index, step) in wave.enumerated() {
                group.addTask {
                    let result = try await self.runStep(step, index: indexOf[step.id] ?? index, total: total, session: session)
                    return (index, result)
                }
            }
            var ordered = Array<HandActionResult?>(repeating: nil, count: wave.count)
            for try await (idx, result) in group { ordered[idx] = result }
            return ordered.compactMap { $0 }
        }
    }

    private func makeContext(session: TraceSession, step: PlanStep) -> ExecContext {
        let markFirst: @Sendable () -> Void = {
            session.mark(.firstAction, detail: "tier=\(step.action.tier.rawValue) \(step.description)")
        }
        return ExecContext(
            catalog: catalog,
            hands: HandSet(url: urlHand, script: scriptHand, ax: axHand),
            options: runOptions, events: events, onFirstAction: markFirst, tables: tables
        )
    }

    /// The real user touched the mouse or keyboard: a step that needs their hands or the front window waits until they
    /// have been quiet for a moment (or stop). Everything else goes on at once.
    private func pauseWhileUserActive(before step: PlanStep, session: TraceSession) async throws {
        guard !Self.worksInBackground(step.action) else { return }
        if let gate = activityGate, gate.isActive {
            session.mark(.userPause)
            events?.emit(.caption("Жду, пока освободятся руки"))
            while gate.isActive {
                try checkStop()
                try await Task.sleep(for: .milliseconds(50))
            }
            try checkStop()
            session.mark(.userResume)
        }
    }

    /// Asks before a front-aimed step when the app in front is not the one the command was given over.
    private func confirmSameApp(before step: PlanStep, session: TraceSession) async throws {
        // Keys never land in an app the command was not given over: the person may have moved on while it was thought about.
        // A risky step asks by itself, with its «да» already bound to the window in front.
        guard Self.aimsAtFront(step.action), riskPolicy.classify(step.action) != .requiresConfirmation else { return }
        // Again if they moved on while the card was open: a «да» is for the app named on it.
        while let anchor = runAnchor, let now = front(), now.pid != anchor.pid {
            let request = ConfirmationRequest(action: step.description, recipient: now.name, detail: "Команда была дана в «\(anchor.name)»")
            guard confirmation != nil else { throw EngineError.requiresConfirmation(request.oneLine) }
            guard await askDecision(request, session: session, explicit: true).approved else { throw EngineError.declined(request.oneLine) }
            try checkStop()
            runAnchor = now
        }
    }

    /// Where the cursor should fly for this step, when it is known before the step runs.
    /// Steps that move the pointer themselves (the Dock or Spotlight path of «открой …»).
    private static func selfPresenting(_ step: PlanStep) -> Bool {
        if case .openApp = step.action { return true }
        return false
    }

    private func targetPoint(of step: PlanStep) -> CGPoint? {
        switch step.action {
        case .clickElementRef(let ref):
            return axHand.elementFrame(ref: ref).map { CGPoint(x: $0.midX, y: $0.midY) }
        default:
            return nil
        }
    }

    private func runStep(_ step: PlanStep, index: Int, total: Int, session: TraceSession) async throws -> HandActionResult {
        try checkStop()
        try await pauseWhileUserActive(before: step, session: session)
        // Sensitive Window Shield: a password manager or a system password sheet in front is never read or typed into.
        if let why = shieldRefusal(for: step.action) {
            session.mark(.stepFinished, detail: "\(index + 1)/\(total) shielded")
            await logStep(step, session: session, result: "shielded", summary: why, ms: 0)
            throw EngineError.refused(why)
        }
        try await confirmSameApp(before: step, session: session)
        // Untrusted Context Firewall: after reading third-party text, anything that carries data out asks first,
        // with the exact place and text on the card. The «да» covers this one step.
        if runTaint.isTainted, let egress = UntrustedContextFirewall.egress(step.action, composed: runTaint.composedText) {
            let card = egress.card(reason: runTaint.reasonLine)
            let request = ConfirmationRequest(action: card.action, recipient: card.recipient, detail: card.detail)
            let scope = consentScope(for: [step])
            guard confirmation != nil else {
                await logStep(step, session: session, result: "needs_yes", summary: "untrusted: " + step.description, ms: 0)
                throw EngineError.requiresConfirmation(request.oneLine)
            }
            guard await askConfirmation(request, session: session, scope: scope) else {
                await logStep(step, session: session, result: "declined", summary: "untrusted: " + step.description, ms: 0)
                throw EngineError.declined(request.oneLine)
            }
            try checkStop()
            runConsent.formUnion(scope)
        }
        session.mark(.stepStarted, detail: "\(index + 1)/\(total) \(step.description)")
        events?.emit(.stepStarted(index: index, total: total, caption: step.description, target: targetPoint(of: step)))
        if let show = visibleActions, !Self.selfPresenting(step),
           let (rect, click) = VisibleOpener.target(for: step, axFrame: { [axHand] in axHand.elementFrame(ref: $0) }) {
            await show(rect, step.description, click)
            try checkStop()
        }
        let began = ContinuousClock.now
        func elapsedMs() -> Double {
            let d = began.duration(to: .now)
            return Double(d.components.seconds) * 1000 + Double(d.components.attoseconds) / 1e15
        }
        // Speculation already read this window while the user was speaking: the read is not repeated.
        // It is adopted only if the window is still the same one; otherwise the step reads it again below.
        if let key = Self.reuseKey(step.action), let done = reusable.removeValue(forKey: key), let snap = adoptSpeculativeRead(done) {
            let result = HandActionResult(tier: .accessibility, summary: "Снимок \(snap.appName): \(snap.elements.count) элем. (прочитан, пока вы говорили)",
                                          detail: "engine=\(snap.engineName) speculative", snapshot: snap)
            session.mark(.speculativeReused, detail: "\(index + 1)/\(total) \(key) rev=\(done.revision)")
            session.mark(.snapshotCollected, detail: "engine=\(snap.engineName) elements=\(snap.elements.count) speculative")
            session.mark(.stepFinished, detail: "\(index + 1)/\(total) ok \(result.summary)")
            events?.emit(.stepFinished(index: index, ok: true, target: result.target))
            await logStep(step, session: session, result: "ok", summary: "speculative: " + result.summary, ms: 0)
            runTaint.observe(step.action)
            return result
        }
        do {
            let result = try await perform(step, session: session)
            if Self.bringsForward(step.action) { runAnchor = front() }
            runTaint.observe(step.action)
            if let u = result.undo, !runIsUndo, !runOptions.dryRun { runUndo.append(u) }
            // More steps follow a page that is still loading: the next one would act on a blank tab.
            if case .openURL = step.action, index + 1 < total, urlHand.interceptor == nil, !runOptions.dryRun {
                await PageLoad.waitIfBrowser(script: scriptHand)
                try checkStop()
            }
            // The hand calls onFirstAction at dispatch. Completion is not a substitute.
            // A step reporting success alone does not imply a visible change.
            if let evidence = result.visualEvidence {
                session.mark(.visibleResult, detail: evidence.rawValue)
            }
            session.mark(.stepFinished, detail: "\(index + 1)/\(total) ok \(result.summary)")
            events?.emit(.stepFinished(index: index, ok: true, target: result.target))
            await logStep(step, session: session, result: "ok", summary: result.summary, ms: elapsedMs())
            return result
        } catch {
            session.mark(.stepFinished, detail: "\(index + 1)/\(total) failed \(error.localizedDescription)")
            events?.emit(.stepFinished(index: index, ok: false, target: nil))
            let outcome: String
            if error is CancellationError { outcome = "cancelled" }
            else if case EngineError.declined = error { outcome = "declined" }
            else if case EngineError.requiresConfirmation = error { outcome = "needs_yes" }
            else { outcome = "failed" }
            await logStep(step, session: session, result: outcome, summary: error.localizedDescription, ms: elapsedMs())
            await askForPermissionIfNeeded(error, step: step)
            throw error
        }
    }

    private func perform(_ step: PlanStep, session: TraceSession) async throws -> HandActionResult {
        let ctx = makeContext(session: session, step: step)
        let markFirst = ctx.onFirstAction

        switch step.action {
        case .openApp(let app):
            // Dock or Spotlight first, checked; anything that did not work falls back to a direct launch.
            if let show = visibleActions,
               let r = try await VisibleOpener.openApp(app, presenter: show, markFirst: { markFirst?() }) { return r }
            try checkStop()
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
            let el = axHand.element(ref: ref)
            try await confirmRiskyClick(label: el?.title ?? "", role: el?.axRole, step: step, session: session)
            return try axHand.click(ref: ref, onFirstAction: markFirst)

        case .clickElementByName(let query, let preferredRole):
            try await confirmRiskyClick(label: query, step: step, session: session)
            let askedFor = RiskTable.clickRequest(label: query)?.action.components(separatedBy: ":").first
            // The button that would be pressed is looked at too, not only the words asked for: «нажми купи» presses «Купить».
            if let snap = (try? axHand.captureActiveWindow(maxElements: 300))?.snapshot {
                let refs: [Int]
                switch ElementFinder.decide(query, role: preferredRole, in: snap.elements) {
                case .unique(let ref): refs = [ref]
                case .ambiguous(let several): refs = several
                case .none: refs = []
                }
                for ref in refs {
                    guard let el = snap.elements.first(where: { $0.ref == ref }),
                          let req = RiskTable.clickRequest(label: el.title, axRole: el.axRole) else { continue }
                    // «нажми купи» was already asked about as «Купить»: the same «да» covers the button «Купить».
                    if refs.count == 1, req.action.components(separatedBy: ":").first == askedFor { break }
                    try await confirmRiskyClick(label: el.title, role: el.axRole, step: step, session: session)
                    break
                }
            }
            do {
                return try axHand.clickByName(query, preferredRole: preferredRole, onFirstAction: markFirst)
            } catch HandError.elementNotFound(let what) {
                // Tier 3 found no such button: many buttons have a shortcut, and tier 4 presses it (the risk table still looks at it).
                guard let combo = FallbackTable.shortcut(forLabel: query) else { throw HandError.elementNotFound(what) }
                session.mark(.stepStarted, detail: "fallback tier 4: \(combo) вместо «\(query)»")
                return try await performOp(OpCall("keys.press", ["combo": combo]), step: step, ctx: ctx, session: session)
            }

        case .blockedAction(let reason):
            throw EngineError.forbidden(reason)

        case .confirmableAction(let summary):
            throw EngineError.requiresConfirmation(summary)

        case .op(let call):
            return try await performOp(call, step: step, ctx: ctx, session: session)
        }
    }

    private func performOp(
        _ call: OpCall, step: PlanStep, ctx baseCtx: ExecContext, session: TraceSession
    ) async throws -> HandActionResult {
        var ctx = baseCtx
        switch call.name {
        case "reply":
            ctx.markFirst()
            let answer = call.args["text"] ?? ""
            var text = answer
            var summary = call["scene_answer"] == "1" ? "Ответ по окну" : ConversationMemory.short(answer, 120)
            // A written text (a prompt, a letter) is shown in full under the short answer and kept for paste_text.
            // Logs and traces get only its size, never its words.
            if let artifact = call.args["artifact"], !artifact.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                text = answer.isEmpty ? artifact : answer + "\n\n" + artifact
                summary += " · текст \(artifact.count) симв."
            }
            var r = HandActionResult(tier: .urlAndWorkspace, summary: summary, reply: text)
            // The model's own answer is a sticker that stays (next to what it is about); a written text stays a note.
            if call.args["pin"] == "1", text == answer, answer.count <= Self.pinnedReplyMax {
                r.pin = StickerPin(near: StickerOps.anchor(call, ax: axHand))
            } else {
                r.keepNote = true
            }
            return r
        case "agent.stop":
            ctx.markFirst()
            return HandActionResult(tier: .urlAndWorkspace, summary: "Остановлено")
        case "agent.consent":
            // A library command that declares its own risk, run by the model: one «да» for its steps (named in `steps`),
            // asked before any of them starts. Its steps depend on this one, so «нет» skips them all.
            let lines = (call.args["items"] ?? "").split(separator: "\n").map(String.init).filter { !$0.isEmpty }
            let request = ConfirmationRequest(action: call.args["action"] ?? step.description, recipient: call.args["recipient"], items: lines)
            let ids = (call.args["steps"] ?? "").split(separator: "\n").map(String.init)
            guard confirmation != nil else { throw EngineError.requiresConfirmation(request.oneLine) }
            guard await askConfirmation(request, session: session) else { throw EngineError.declined(request.oneLine) }
            try checkStop()
            // The steps come from the same library command with fixed arguments: approved by id.
            runApprovedSteps.formUnion(ids)
            return HandActionResult(tier: .urlAndWorkspace, summary: "Подтверждено: \(request.action)", detail: "yes")
        case "agent.ask":
            // The model asks the user before something it is unsure about; the answer goes back to the model.
            guard confirmation != nil else { return HandActionResult(tier: .urlAndWorkspace, summary: "Подтверждение недоступно", detail: "no") }
            let request = ConfirmationRequest(action: call.args["action"] ?? step.description, recipient: call.args["recipient"])
            let yes = await askConfirmation(request, session: session)
            return HandActionResult(tier: .urlAndWorkspace, summary: yes ? "Пользователь: да" : "Пользователь: нет", detail: yes ? "yes" : "no")
        case "agent.help":
            ctx.markFirst()
            let text = "Скажите, что сделать: «открой Заметки», «громкость 30», «закрой вкладки про YouTube», «найди в Википедии Swift»."
            return HandActionResult(tier: .urlAndWorkspace, summary: text, reply: text)
        case "agent.mode":
            ctx.markFirst()
            let rawMode = call.args["mode"] ?? "fast"
            let speed: ModelSpeed = rawMode == "accurate" ? .accurate : .fast
            UserDefaults.standard.set(speed.rawValue, forKey: "skydrive.modelMode")
            onModelSpeedChanged?(speed)
            return HandActionResult(tier: .urlAndWorkspace, summary: speed == .accurate ? "Режим: точный" : "Режим: быстрый", reply: speed == .accurate ? "Режим: точный" : "Режим: быстрый")
        case "agent.repeat":
            ctx.markFirst()
            guard let prev = repeatablePlan else { throw HandError.actionFailed("Повторять нечего") }
            // A prior approval belongs only to that run. A declared risk may exceed the individual steps.
            if prev.declaredRisk == .requiresConfirmation {
                let request = ConfirmationRequest(action: prev.steps.map(\.description).joined(separator: ", "))
                let scope = consentScope(for: prev.steps)
                guard confirmation != nil else { throw EngineError.requiresConfirmation(request.oneLine) }
                guard await askConfirmation(request, session: session, scope: scope) else { throw EngineError.declined(request.oneLine) }
                runConsent.formUnion(scope)
            }
            var results: [HandActionResult] = []
            for (i, st) in prev.steps.enumerated() {
                try checkStop()
                try await pauseWhileUserActive(before: st, session: session)
                let risk = riskPolicy.classify(st.action)
                if risk == .forbidden { throw EngineError.forbidden(st.description) }
                if let why = shieldRefusal(for: st.action) { throw EngineError.refused(why) }
                try await confirmSameApp(before: st, session: session)
                if risk == .requiresConfirmation, prev.declaredRisk != .requiresConfirmation {
                    let request = ConfirmationRequest(action: st.description)
                    let scope = ConsentScope(consentTokens(for: st, index: i, in: prev.steps))
                    guard confirmation != nil else { throw EngineError.requiresConfirmation(request.oneLine) }
                    guard await askConfirmation(request, session: session, scope: scope) else { throw EngineError.declined(request.oneLine) }
                    try checkStop()
                    runConsent.formUnion(scope)
                }
                let r = try await perform(st, session: session)
                if Self.bringsForward(st.action) { runAnchor = front() }
                if let u = r.undo, !runIsUndo, !runOptions.dryRun { runUndo.append(u) }
                results.append(r)
            }
            return HandActionResult(tier: .urlAndWorkspace, summary: "Повторено: " + prev.routeName, reply: results.last(where: { $0.reply != nil })?.reply)
        case "ax.snapshot":
            return try await perform(PlanStep(id: step.id, action: .captureWindowSnapshot(maxElements: Int(call.args["max"] ?? "") ?? 300), description: step.description), session: session)
        case "ax.observe":
            return try await observeAfterAction(call, step: step, session: session)
        case "ax.click_ref":
            guard let r = Int(call.args["ref"] ?? "") else { throw HandError.actionFailed("Нет номера элемента") }
            return try await perform(PlanStep(id: step.id, action: .clickElementRef(r), description: step.description), session: session)
        case "ax.click_name":
            return try await perform(PlanStep(id: step.id, action: .clickElementByName(call.args["name"] ?? "", preferredRole: call.args["role"]), description: step.description), session: session)
        case "ax.click_find":
            return try await clickFind(call, step: step, ctx: ctx, session: session)
        default:
            break
        }

        guard let handler = registry.handler(for: call.name) else {
            throw HandError.unsupported("Операция недоступна: \(call.name)")
        }

        var request: ConfirmationRequest?
        switch try await handler.preflight(call, context: ctx) {
        case .proceed: break
        case .refuse(let why): throw EngineError.refused(why)
        case .confirm(let r): request = r
        }
        if request == nil, RiskTable.classify(call) == .requiresConfirmation {
            request = ConfirmationRequest(action: step.description)
        }
        // Already on the card the user said «да» to: exactly this step, these arguments, the same app in front.
        // A reviewed list (tabs, windows) is always shown again: the «да» is bound to the exact items on it.
        let covered = request?.reviewedTargets == nil
            && (runApprovedSteps.contains(step.id) || runConsent.covers(stepID: step.id, action: call.name, args: call.args, front: front()))
        if let asked = request, !covered {
            guard confirmation != nil else { throw EngineError.requiresConfirmation(asked.oneLine) }
            let decision = await askDecision(asked, session: session)
            guard decision.approved else { throw EngineError.declined(asked.oneLine) }
            try checkStop()
            // Items unticked on the card stay as they are: the op gets only what was left ticked.
            if !decision.excluded.isEmpty {
                guard let remaining = asked.removing(decision.excluded) else { throw EngineError.declined(asked.oneLine) }
                request = remaining
            }
        }
        ctx.confirmed = true
        ctx.reviewedTargets = request?.reviewedTargets
        return try await handler.perform(call, context: ctx)
    }

    private var repeatablePlan: ExecutionPlan?

    /// click_element / focus_and_paste found several equal elements and pressed none of them (see `clickFind`).
    static func leftChoiceOpen(_ r: HandActionResult) -> Bool { r.detail?.hasPrefix("ambiguous") == true }

    /// click_element / focus_and_paste: the window is read and the element found here, in one go, with no model turn.
    /// One clear match is pressed (or focused) after the label risk check; several equal ones come back as a list,
    /// and the snapshot they are numbered in stays live, so the model's `click(@N)` hits the same element.
    /// `wait=1`: the window may still be drawing (an app just opened), so the read is repeated for up to 2.5 s.
    private func clickFind(_ call: OpCall, step: PlanStep, ctx: ExecContext, session: TraceSession) async throws -> HandActionResult {
        let query = (call.args["query"] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { throw HandError.actionFailed("Не сказано, что нажать") }
        let role = call.args["role"].flatMap { $0.isEmpty ? nil : $0 }
        let deadline = ContinuousClock.now + .milliseconds(call.args["wait"] == "1" ? 2500 : 0)
        while true {
            try checkStop()
            let read = try axHand.captureActiveWindow(maxElements: 300)
            guard let snap = read.snapshot else { throw HandError.noActiveWindow }
            switch ElementFinder.decide(query, role: role, in: snap.elements) {
            case .unique(let ref):
                let found = snap.elements.first { $0.ref == ref }
                let title = found?.title ?? query
                session.mark(.snapshotCollected, detail: "engine=\(snap.engineName) elements=\(snap.elements.count) find «\(query)» → @\(ref)")
                // The label that is pressed decides; the words asked for are checked too («отправь» → «Готово»).
                // A tab or a row («Отправленные», «Payments») only switches the view, whatever the words were.
                try await confirmRiskyClick(label: title, role: found?.axRole, step: step, session: session)
                if RiskTable.clickRequest(label: title, axRole: found?.axRole) == nil {
                    try await confirmRiskyClick(label: query, role: found?.axRole, step: step, session: session)
                }
                if call.args["focus"] == "1" { return try axHand.focus(ref: ref, onFirstAction: ctx.onFirstAction) }
                return try axHand.click(ref: ref, onFirstAction: ctx.onFirstAction)
            case .ambiguous(let refs):
                // The titles go to the model: third-party text.
                runTaint.mark("содержимое окна")
                let lines = refs.compactMap { r in snap.elements.first { $0.ref == r }?.formattedLine }
                return HandActionResult(tier: .accessibility, summary: "Несколько вариантов «\(query)»: \(refs.count)", visibleConfirmed: false,
                                        detail: "ambiguous: several elements fit «\(query)»; call click with one ref\n" + lines.joined(separator: "\n"),
                                        snapshot: snap)
            case .none:
                if ContinuousClock.now >= deadline { throw HandError.elementNotFound(query) }
                try await waitForWindowChange()
            }
        }
    }

    /// MVP-3: the window after the model's steps, read once so the model sees what they did. A page that is loading is
    /// waited for; other windows get up to 300 ms to redraw (less when they say they changed). The snapshot becomes the
    /// live one, so the model's next `click(@N)` hits these refs. An AX tree with nothing in it is said so; reading the screen
    /// text is then the model's own `screen_ocr` call, which goes through the shield like any step.
    /// A password manager in front is not read at all; the firewall counts a read as a window read. The step never fails:
    /// a window it cannot read is said so (detail «unread: …»), and the run goes on.
    private func observeAfterAction(_ call: OpCall, step: PlanStep, session: TraceSession) async throws -> HandActionResult {
        func unread(_ why: String) -> HandActionResult {
            HandActionResult(tier: .accessibility, summary: "Окно не прочитано", visibleConfirmed: false, detail: "unread: " + why)
        }
        if runOptions.dryRun { return unread("dry-run") }
        if call.args["after"] == "url", urlHand.interceptor == nil {
            await PageLoad.waitIfBrowser(script: scriptHand)
        } else if call.args["wait"] != "0" {
            try await waitForWindowChange(limit: .milliseconds(300))
        }
        try checkStop()
        if let why = shieldRefusal(for: .captureWindowSnapshot(maxElements: 1)) { return unread(why) }
        let snap: WindowSnapshot
        do {
            guard let s = try axHand.captureActiveWindow(maxElements: Int(call.args["max"] ?? "") ?? 120).snapshot else { return unread("нет активного окна") }
            snap = s
        } catch {
            return unread((error as? LocalizedError)?.errorDescription ?? "\(error)")
        }
        session.mark(.snapshotCollected, detail: "engine=\(snap.engineName) elements=\(snap.elements.count) observe")
        return HandActionResult(tier: .accessibility, summary: "Смотрю, что получилось: \(snap.elements.count) элем.", visibleConfirmed: false, snapshot: snap)
    }

    /// The longest model answer that is pinned as a sticker; a longer one is shown as a note.
    static let pinnedReplyMax = 110

    /// The live window snapshot (the one @N refs point into), if any.
    public func latestWindow() -> WindowSnapshot? { axHand.snapshotEngine.latestSnapshot() }

    /// Whether `ax.observe` can read a real or a test window now. Never in dry-run, never without Accessibility, and a test
    /// that fakes the web (URL interceptor) does not read the real screen of the machine it runs on.
    public func canObserveWindow() -> Bool {
        guard !runOptions.dryRun, axHand.isTrusted() else { return false }
        if urlHand.interceptor != nil, axHand.snapshotEngine is SwiftAXSnapshotEngine { return false }
        return true
    }

    /// Between two reads of a window that is still being drawn: goes on as soon as the front app says its window or
    /// focus changed, and after 150 ms at the latest. An app that cannot be observed gets the plain 150 ms pause.
    private func waitForWindowChange(limit: Duration = .milliseconds(150)) async throws {
        if let pid = front()?.pid,
           let wait = await AXNotificationWait.armed(
            [kAXFocusedWindowChangedNotification as String, kAXWindowCreatedNotification as String,
             kAXFocusedUIElementChangedNotification as String, kAXLayoutChangedNotification as String],
            element: AXUIElementCreateApplication(pid), pid: pid) {
            _ = await wait.wait(timeout: limit)
            try checkStop()
            return
        }
        try await Task.sleep(for: limit)
    }

    /// Sending, paying, deleting: the label of the button decides, not the model or the library.
    private func confirmRiskyClick(label: String, role: String? = nil, step: PlanStep, session: TraceSession) async throws {
        guard let request = RiskTable.clickRequest(label: label, axRole: role) else { return }
        if runApprovedSteps.contains(step.id) || runConsent.covers(stepID: step.id, action: Self.clickConsentAction, args: ["label": label], front: front()) { return }
        guard confirmation != nil else { throw EngineError.requiresConfirmation(request.oneLine) }
        guard await askConfirmation(request, session: session) else { throw EngineError.declined(request.oneLine) }
        try checkStop()
    }

    // MARK: consent: what one «да» covers

    static let clickConsentAction = "ax.click"
    public static let undoRoute = "agent.undo"

    /// The label a click step will be judged by (RiskTable.clickRequest), when it is known before the step runs.
    private func clickLabel(_ action: StepAction) -> String? {
        switch action {
        case .clickElementRef(let ref): return axHand.elementTitle(ref: ref)
        case .clickElementByName(let q, _): return q
        case .op(let c) where c.name == "ax.click_ref": return Int(c.args["ref"] ?? "").flatMap { axHand.elementTitle(ref: $0) }
        case .op(let c) where c.name == "ax.click_name": return c.args["name"]
        case .op(let c) where c.name == "ax.click_find": return c.args["query"]
        default: return nil
        }
    }

    /// The role of the element a click step presses by ref, when the latest snapshot has it.
    private func clickRole(_ action: StepAction) -> String? {
        switch action {
        case .clickElementRef(let ref): return axHand.element(ref: ref)?.axRole
        case .op(let c) where c.name == "ax.click_ref": return Int(c.args["ref"] ?? "").flatMap { axHand.element(ref: $0)?.axRole }
        default: return nil
        }
    }

    /// Steps that act on whatever is in front: keys, a paste, a click, the front app's menu.
    static func aimsAtFront(_ action: StepAction) -> Bool {
        switch action {
        case .clickElementRef, .clickElementByName: return true
        case .op(let c):
            if c.name == "menu.click" || c.name == "win.action" || c.name == "win.close_all" { return (c.args["app"] ?? "front") == "front" }
            return ["keys.press", "keys.type", "keys.click_at", "text.paste", "ax.click_ref", "ax.click_name", "ax.click_find",
                    "sel.replace", "sel.append"].contains(c.name)
        default: return false
        }
    }

    /// Steps that neither press, type, open nor bring anything forward. Everything not listed waits for a quiet moment.
    static let backgroundOps: Set<String> = [
        "reply", "say", "agent.repeat", "agent.help", "agent.mode", "ui.sticker", "ui.stickers_clear",
        "vol.set", "vol.change", "vol.mute", "vol.get", "bright.set", "bright.change", "bright.get",
        "appearance.set", "appearance.get", "dnd.set", "wifi.set", "wifi.status", "caffeinate.set", "display.count",
        "media.now_playing", "agent.stop",
        "timer.start", "timer.adjust", "timer.cancel", "timer.status", "reminders.add",
        "calc.eval", "convert.unit", "random.roll", "time.in_city", "info.get",
        "weather.get", "schedule.read", "profile.set", "profile.get", "sys.diagnose", "sys.notifications",
        "app.list_running", "app.frontmost", "br.tabs.list", "br.tab.info", "fs.startup_disk",
    ]
    static func worksInBackground(_ action: StepAction) -> Bool {
        // What asks for a «да» waits too: its card must not come up over a game.
        guard case .op(let c) = action else { return false }
        return backgroundOps.contains(c.name) && RiskTable.classify(c) != .requiresConfirmation
    }

    /// Own steps after which another app is rightly in front: only after them the command belongs to the new window.
    /// Anything else (a copy, a read, typed text) leaves it where it was given.
    static func bringsForward(_ action: StepAction) -> Bool {
        switch action {
        case .openApp, .openURL, .hideApp: return true
        case .op(let c):
            return ["app.open", "app.activate", "app.previous", "app.reveal", "app.quit", "app.force_quit",
                    "app.hide", "app.hide_all_windows", "url.open", "clip.open_url", "media.search",
                    "notes.new", "calendar.new_event", "mail.compose", "msg.compose",
                    "br.tab.goto", "br.tab.new", "br.tab.restore", "br.tabs.reopen", "br.window",
                    "fs.open_folder", "fs.open_named", "fs.open_result", "fs.reveal_named", "fs.finder_new_window", "fs.latest",
                    "fs.new_folder", "fs.new_file"].contains(c.name)
        default: return false
        }
    }

    /// The app a front-aimed step at `index` will meet: the one an earlier step brings forward, or the one in front now.
    private func consentTarget(index: Int, in steps: [PlanStep]) -> ConsentTarget {
        guard steps.indices.contains(index), Self.aimsAtFront(steps[index].action) else { return .none }
        for st in steps[..<index].reversed() {
            switch st.action {
            case .openApp(let a): return .bundle(a.bundleID)
            case .openURL(_, let a):
                // A link opens in some browser: which one is in front afterwards cannot be told here.
                if let a { return .bundle(a.bundleID) }
                return .none
            case .op(let c) where ["app.open", "app.activate"].contains(c.name):
                let raw = c.args["app"] ?? ""
                if let a = catalog.app(bundleID: raw) ?? catalog.bestMatch(for: raw, threshold: 0.8)?.app { return .bundle(a.bundleID) }
                return .none
            case .op(let c) where c.name.hasPrefix("br.") || c.name == "url.open" || c.name == "fs.open_named":
                return .none
            default:
                continue
            }
        }
        if let f = front() { return .process(f.pid) }
        return .none
    }

    /// Every check a step can meet (its op, its click label), bound to the app it will act on.
    private func consentTokens(for step: PlanStep, index: Int, in steps: [PlanStep]) -> [ConsentToken] {
        let target = consentTarget(index: index, in: steps)
        let (name, args) = Self.describe(step.action)
        var out = [ConsentToken(stepID: step.id, action: name, args: args, target: target)]
        if let label = clickLabel(step.action) {
            out.append(ConsentToken(stepID: step.id, action: Self.clickConsentAction, args: ["label": label], target: target))
        }
        return out
    }

    private func consentScope(for steps: [PlanStep]) -> ConsentScope {
        ConsentScope(steps.enumerated().flatMap { i, st in consentTokens(for: st, index: i, in: steps) })
    }

    /// The card lines for every risky step of a plan, and what the «да» covers. A declared plan risk covers all steps.
    private func consentPlan(_ plan: ExecutionPlan, declared: Bool) -> (items: [ConsentItem], scope: ConsentScope) {
        var items: [ConsentItem] = []
        var scope = ConsentScope()
        for (i, st) in plan.steps.enumerated() {
            var risky = false
            if riskPolicy.classify(st.action) == .requiresConfirmation {
                risky = true
                items.append(ConsentItem(stepID: st.id, description: st.description, target: humanTarget(st, index: i, in: plan.steps)))
            }
            if let label = clickLabel(st.action), let req = RiskTable.clickRequest(label: label, axRole: clickRole(st.action)) {
                risky = true
                items.append(ConsentItem(stepID: st.id, description: req.action, target: humanTarget(st, index: i, in: plan.steps)))
            }
            if risky || declared {
                for t in consentTokens(for: st, index: i, in: plan.steps) { scope.insert(t) }
            }
        }
        if declared && items.isEmpty {
            items = plan.steps.enumerated().map { i, st in ConsentItem(stepID: st.id, description: st.description, target: humanTarget(st, index: i, in: plan.steps)) }
        }
        return (items, scope)
    }

    /// Who or what a step is aimed at, in words, for the card.
    private func humanTarget(_ step: PlanStep, index: Int, in steps: [PlanStep]) -> String? {
        switch step.action {
        case .openURL(let u, _): return u.host
        case .op(let c):
            if let to = c.args["to"], !to.isEmpty { return to }
            if let url = c.args["url"].flatMap(URL.init(string:)), let h = url.host { return h }
        default: break
        }
        switch consentTarget(index: index, in: steps) {
        case .bundle(let id): return catalog.app(bundleID: id)?.displayName ?? id
        case .process: return front()?.name
        case .none: return nil
        }
    }

    // MARK: undo

    /// Takes back the last reversible command (UndoCenter) through the same engine, risk table and hands.
    /// nil: nothing to take back.
    public func undoLast() async -> ExecutionOutcome? {
        guard let entry = undo.pop() else { return nil }
        let steps = entry.inverse.enumerated().map { i, call in
            PlanStep(id: "undo\(i)", action: .op(call), dependsOn: i == 0 ? [] : ["undo\(i - 1)"], description: "Возвращаю: \(entry.title)")
        }
        let plan = ExecutionPlan(inputText: "отмени", routeName: Self.undoRoute, confidence: 1, steps: steps,
                                 say: "Вернул как было: \(entry.title)", source: .reflex)
        let outcome = await execute(plan: plan)
        // A refusal, a failure or a stop in the middle: the steps already done stay done, the rest is offered again.
        if outcome.trace.status != .succeeded {
            let done = min(outcome.stepResults.count, entry.inverse.count)
            let rest = Array(entry.inverse.dropFirst(done))
            if !rest.isEmpty { undo.restore(UndoEntry(id: entry.id, title: entry.title, inverse: rest, createdAt: entry.createdAt)) }
        }
        events?.emit(.undoAvailable(undo.latest?.title))
        return outcome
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

    // MARK: speculative execution (while the user is still speaking)

    /// Key under which a speculative result can stand in for a step of the final plan. Only window reads are
    /// reused as results; an early launch is completed by the final step's activation.
    static func reuseKey(_ action: StepAction) -> String? {
        switch action {
        case .captureWindowSnapshot: return "ax.window"
        case .op(let c) where c.name == "ax.snapshot": return "ax.window"
        default: return nil
        }
    }

    static func reuseKey(_ kind: SpeculativeKind) -> String {
        kind.readsWindow ? "ax.window" : kind.key
    }

    /// Runs one allowed speculative step. Never takes the run slot, never asks, never shows anything, never runs
    /// next to a real command, in a dry run, after a stop, or for a plan version that is no longer current.
    /// Returns nil when it was refused before any effect, or when it was a read whose result came too late
    /// (a real run, a stop or a new version revoked it meanwhile). A launch is always returned: it must be tracked.
    public func speculate(_ kind: SpeculativeKind, revision: Int, gate: SpeculationGate, epoch: Int) async -> SpeculativeRecord? {
        guard epoch == stopEpoch, !runBusy, !runOptions.dryRun, gate.allows(revision),
              riskPolicy.classify(kind.equivalentAction) == .reversible else { return nil }
        speculationGate = gate
        let task = Task { () -> SpeculativeRecord? in
            // The last check sits right before the hand call, with no suspension in between.
            let allowed: () -> Bool = {
                let current = self.stopEpoch, busy = self.runBusy
                return !Task.isCancelled && epoch == current && !busy && gate.allows(revision)
            }
            let started = ContinuousClock.now
            func record(_ ok: Bool, _ summary: String, launched: Bool = false, _ r: HandActionResult? = nil) -> SpeculativeRecord {
                SpeculativeRecord(kind: kind, revision: revision, startedAt: started, finishedAt: .now, ok: ok,
                                  summary: summary, launchedApp: launched, result: r)
            }
            switch kind {
            case .openApp(let app):
                let wasRunning = NSRunningApplication.runningApplications(withBundleIdentifier: app.bundleID).contains { !$0.isTerminated }
                // Already running: nothing to prepare, and nothing to take back later.
                if wasRunning { return record(true, "Уже запущено: \(app.displayName)") }
                guard allowed() else { return nil }
                // Quiet launch: no activation (the user may still correct), no Dock or Spotlight, no pointer.
                do {
                    let r = try await self.urlHand.openApp(app, activates: false)
                    var rec = record(true, r.summary, launched: true, r)
                    if let proc = NSRunningApplication.runningApplications(withBundleIdentifier: app.bundleID).first(where: { !$0.isTerminated }) {
                        rec.pid = proc.processIdentifier
                        rec.launchDate = proc.launchDate
                    }
                    return rec
                } catch {
                    return record(false, error.localizedDescription)
                }
            case .listTabs(let browser):
                let call = OpCall("br.tabs.list", ["browser": browser])
                guard let handler = self.registry.handler(for: call.name) else { return nil }
                let ctx = ExecContext(catalog: self.catalog, hands: HandSet(url: self.urlHand, script: self.scriptHand, ax: self.axHand),
                                      options: self.runOptions, events: nil, onFirstAction: nil, tables: self.tables)
                do {
                    guard case .proceed = try await handler.preflight(call, context: ctx), allowed() else { return nil }
                    let r = try await handler.perform(call, context: ctx)
                    guard gate.allows(revision), epoch == self.stopEpoch else { return nil }   // late: not used
                    return record(true, r.summary, r)
                } catch {
                    return record(false, error.localizedDescription)
                }
            case .readWindow, .findElement:
                // A password manager in front is never read, not even early.
                guard self.shieldRefusal(for: .captureWindowSnapshot(maxElements: 300)) == nil else { return nil }
                guard self.axHand.isTrusted(), allowed() else { return nil }
                do {
                    // Kept aside: the live ref table (what @N, clicks and the label risk check use) is not replaced.
                    let staged = try self.axHand.snapshotEngine.stageActiveWindow(maxElements: 300)
                    let snap = staged.snapshot
                    let r = HandActionResult(tier: .accessibility, summary: "Снимок \(snap.appName): \(snap.elements.count) элем.",
                                             detail: "engine=\(snap.engineName) staged", snapshot: snap)
                    var rec: SpeculativeRecord
                    if case .findElement(let q, let role) = kind {
                        let found = SwiftAXSnapshotEngine.bestElementRef(q, in: snap, preferredRole: role).flatMap { ref in snap.elements.first { $0.ref == ref } }
                        rec = record(true, found.map { "найдено \($0.formattedLine)" } ?? "не найдено", r)
                    } else {
                        rec = record(true, r.summary, r)
                    }
                    rec.stagedID = staged.id
                    return rec
                } catch {
                    return record(false, error.localizedDescription)
                }
            }
        }
        speculationTask = task
        let rec = await withTaskCancellationHandler { await task.value } onCancel: { task.cancel() }
        if speculationTask == task { speculationTask = nil }
        return rec
    }

    /// A real run takes the slot: the phrase's speculation is revoked, the step in flight is cancelled, and the run
    /// waits a short, bounded moment for a hand call that cannot be pulled back, so the two never overlap.
    /// Its late result is dropped (a read) or tracked for undo (a launch) by `speculate` itself.
    private func revokeSpeculation() async {
        speculationGate?.close()
        speculationGate = nil
        guard let task = speculationTask else { return }
        task.cancel()
        let began = ContinuousClock.now
        while speculationTask == task, !Task.isCancelled, began.duration(to: .now) < .milliseconds(150) {
            try? await Task.sleep(for: .milliseconds(5))
        }
    }

    /// Publishes a staged window read for the final command, only if the window is still the same one.
    func adoptSpeculativeRead(_ r: SpeculativeRecord) -> WindowSnapshot? {
        guard let id = r.stagedID else { return nil }
        return axHand.snapshotEngine.adoptStaged(id)
    }

    /// Takes back an early launch the final command did not need: the app is hidden, never quit or closed. Not when
    /// it is another process than the one speculation launched, or when it is in front (the user or the command
    /// brought it forward). Runs even from a cancelled task: it is cleanup, not a new step.
    @discardableResult
    public func undoSpeculativeLaunch(_ rec: SpeculativeRecord, session: TraceSession? = nil) async -> Bool {
        guard rec.launchedApp, case .openApp(let app) = rec.kind else { return false }
        if urlHand.interceptor == nil {
            guard let pid = rec.pid, let proc = NSRunningApplication(processIdentifier: pid), !proc.isTerminated,
                  proc.bundleIdentifier == app.bundleID, rec.launchDate == nil || proc.launchDate == rec.launchDate else {
                session?.mark(.speculativeUndone, detail: "\(app.bundleID): not the launched process, left alone")
                return false
            }
            if proc.isActive {
                session?.mark(.speculativeUndone, detail: "\(app.bundleID): in front, kept")
                return false
            }
        }
        let hand = urlHand
        let r = await Task { try? await hand.hideApp(app) }.value
        let ok = r.map { $0.visibleConfirmed || $0.detail == "intercepted" } ?? false
        session?.mark(.speculativeUndone, detail: "hide \(app.bundleID): \(ok ? (r?.summary ?? "") : "не удалось скрыть")")
        return ok
    }

    private func persist(_ trace: CommandTrace) async {
        await traceRecorder.record(trace)
        if let store {
            try? await store.recordTrace(trace)
        }
    }
}

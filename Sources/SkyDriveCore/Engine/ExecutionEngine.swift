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
    private var activations: [String: (app: FrontApp, input: InputTarget?)] = [:]
    private var confirmedField: (id: String, stamp: ObservedWindow, input: InputTarget?)?
    private var reviewedClicks: [String: (ref: Int, observation: ObservedWindow)] = [:]
    /// Tests put a fake front app here; nil ⇒ the real one (and none at all while the hands are intercepted).
    private var frontResolver: (@Sendable () -> FrontApp?)?
    public func setFrontAppResolver(_ r: (@Sendable () -> FrontApp?)?) { frontResolver = r }

    private func front() -> FrontApp? {
        if let frontResolver { return frontResolver() }
        guard urlHand.interceptor == nil, axHand.snapshotEngine is SwiftAXSnapshotEngine else { return nil }
        return SensitiveWindowShield.systemFrontApp()
    }

    /// Why the window in front is off limits for this step (password managers, system password sheets), or nil.
    private func shieldRefusal(for action: StepAction) -> String? {
        guard SensitiveWindowShield.guards(action) else { return nil }
        if let frontResolver {
            let f = frontResolver()
            return SensitiveWindowShield.reason(bundleID: f?.bundleID, appName: f?.name)
        }
        guard urlHand.interceptor == nil, axHand.snapshotEngine is SwiftAXSnapshotEngine else { return nil }
        return SensitiveWindowShield.frontRefusal()
    }

    private func resetRunState(isUndo: Bool, untrusted: [String] = []) {
        runConsent = ConsentScope()
        runTaint = TaintState(sources: untrusted)
        runUndo = []
        runIsUndo = isUndo
        reviewedClicks = [:]
        activations = [:]
        confirmedField = nil
        playbackResults = nil
    }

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
    private var playbackResults: PlaybackResults?
    private var activeSession: TraceSession?
    private var stopRequested = false
    // Steps can be concurrent or nested (repeat). Pair a start with one
    // terminal event, even when a hand cannot return until after Stop.
    private var openSteps: [UUID: (index: Int, total: Int)] = [:]

    private func closeStep(_ token: UUID, session: TraceSession, ok: Bool = false,
                           target: CGRect? = nil, detail: String = "cancelled") {
        guard let step = openSteps.removeValue(forKey: token) else { return }
        session.mark(.stepFinished, detail: "\(step.index + 1)/\(step.total) \(detail)")
        events?.emit(.stepFinished(index: step.index, ok: ok, target: target))
    }

    private func cancelOpenSteps() {
        guard let session = activeSession else { return }
        for token in Array(openSteps.keys) { closeStep(token, session: session) }
    }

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
            cancelOpenSteps()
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
        playbackResults = nil
        stopRequested = true
        stopEpoch += 1
        activeSession?.mark(.stopRequested)
        activeTask?.cancel()
        speculationTask?.cancel()
        cancelOpenSteps()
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
        if YesNo.ignoreVoice(text, awaitingAnswer: false) { return await finishAborted(session: session) }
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
        if outcome.trace.status == .succeeded, !isMeta, !wasDryRun,
           !plan.steps.contains(where: { $0.playbackTarget != nil || $0.searchGoal != nil || $0.message != nil }) { repeatablePlan = plan }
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
        if session.id == activeSession?.id {
            playbackResults = nil
            activations = [:]
            confirmedField = nil
        }
        let status: TraceStatus = Task.isCancelled ? .cancelled : status
        let trace = session.finish(status: status, summary: status == .cancelled ? nil : summary, error: error)
        await persist(trace)
        // What finished well can be taken back as one command, even when a later step failed.
        if !runUndo.isEmpty, !runIsUndo, !runOptions.dryRun {
            let entry = undo.record(steps: runUndo, continuingLevel: plan?.routeName == "followup.level")
            events?.emit(.undoAvailable(entry?.title))
        }
        runUndo = []
        let maySpeak = status == .succeeded && !Task.isCancelled && !runOptions.dryRun
        let answered = maySpeak ? results.last(where: { $0.reply != nil }) : nil
        let reply = maySpeak ? (answered?.reply ?? plan?.say) : nil
        if status == .failed, !Task.isCancelled, let error {
            events?.emit(.caption(String(Secrets.redact(error).prefix(180))))
        }
        if let reply, let pin = answered?.pin {
            events?.emit(.sticker(text: reply, near: pin.near))
        } else if let reply, status == .succeeded, answered?.keepNote == true || Self.isLocalAnswer(plan) {
            // Show explicit questions, without exposing an intermediate tool result or clipboard contents.
            events?.emit(.reply(reply))
        }
        let outcome = ExecutionOutcome(trace: trace, plan: plan, stepResults: results, snapshot: snapshot, reply: reply)
        // On-device reads can contain private text. Never put a screen excerpt into
        // a later provider prompt, a saved artifact or the learned entity dictionary.
        let sceneRead = plan?.routeName.hasPrefix("scene.") == true || plan?.steps.contains { $0.message != nil } == true
        if maySpeak && !sceneRead { conversation.record(outcome) }
        // Learning from repeats only on the real Mac, never in tests that intercept the hands.
        if maySpeak, !sceneRead, usesLiveDesktop() { EntityDictionary.shared.observe(outcome, catalog: catalog) }
        return outcome
    }

    private func nativeMessage(_ action: StepAction) -> Bool {
        guard case .op(let c) = action, c.name == "msg.send" else { return false }
        return registry.handler(for: c.name) is any MessageAddressResolving
    }

    private func requiresLocalReview(_ action: StepAction) -> Bool {
        nativeMessage(action) || InputPolicy.needsFocusedReview(action)
    }

    private func run(plan: ExecutionPlan, session traceSession: TraceSession, options: RunOptions) async -> ExecutionOutcome {
        // Pre-flight risk check on all steps (non-overridable): the table decides, data may only raise.
        let declared = plan.declaredRisk == .requiresConfirmation &&
            !plan.steps.allSatisfy { requiresLocalReview($0.action) }
        var needsConfirmation = declared
        if plan.declaredRisk == .forbidden {
            return await finish(traceSession, plan: plan, status: .failed, error: EngineError.forbidden(plan.routeName).localizedDescription)
        }
        for step in plan.steps {
            if let why = RiskTable.requestRefusal(traceSession.inputText, action: step.action) {
                return await finish(traceSession, plan: plan, status: .failed, error: why)
            }
            switch riskPolicy.classify(step.action) {
            case .forbidden:
                let msg: String
                if case .blockedAction(let reason) = step.action { msg = reason } else { msg = step.description }
                return await finish(traceSession, plan: plan, status: .failed, error: EngineError.forbidden(msg).localizedDescription)
            case .requiresConfirmation:
                // A chat approval can only be scoped once its audience and field are known.
                if step.message != nil || requiresLocalReview(step.action) { continue }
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
        let (items, scope) = consentPlan(plan, declared: declared)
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

            if collectedResults.contains(where: Self.leftChoiceOpen) {
                throw EngineError.refused("Несколько совпадений. Уточни выбор.")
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
                    guard knownIDs.insert(step.id).inserted, !step.dependsOn.contains(step.id) else {
                        let error = EngineError.cyclicPlan
                        onResult(step.id, .failed(error.localizedDescription))
                        throw error
                    }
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
        if stopRequested || Task.isCancelled || streamError is CancellationError || reports.contains(where: {
            if case .cancelled = $0.outcome { return true }
            return false
        }) {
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
        if let e = streamError {
            return await finish(session, plan: plan, status: .failed, error: e.localizedDescription, results: results)
        }
        guard !arrived.isEmpty, reports.count == arrived.count, !results.isEmpty else {
            return await finish(session, plan: plan, status: .failed, error: "Нет подтверждённого результата.", results: results)
        }
        if options.dryRun, !preview.isEmpty {
            events?.emit(.planPreview(preview))
            return await finish(session, plan: plan, status: .succeeded, summary: "Пробный запуск: " + preview.joined(separator: "; "))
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
            phrase: StepRecord.safeText(session.inputText, op: StepRecord.contentOps.contains(session.routeName) ? session.routeName : op),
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
        guard !Task.isCancelled, !stopRequested, let he = error as? HandError else { return }
        let kind: PermissionKind
        switch he {
        case .accessibilityPermissionDenied: kind = .accessibility
        case .permissionRequired(let what):
            let l = what.lowercased()
            if l.contains("запись экрана") { kind = .screenRecording }
            else if l.contains("универсальный") { kind = .accessibility }
            else { return }
        default: return
        }
        guard usesLiveDesktop() || PermissionCenter.statusOverride?(kind) != nil else { return }
        await PermissionCenter.shared.ensure(kind, reason: step.description, events: events)
    }

    private func checkStop() throws {
        if stopRequested || Task.isCancelled { throw CancellationError() }
    }

    private func askConfirmation(_ request: ConfirmationRequest, session: TraceSession, scope: ConsentScope? = nil) async -> Bool {
        await askDecision(request, session: session, scope: scope, explicit: true).approved
    }

    /// The question, and with it the items the person unticked on a list of tabs or windows.
    private func askDecision(_ request: ConfirmationRequest, session: TraceSession, scope: ConsentScope? = nil, explicit: Bool = false) async -> ConfirmationDecision {
        guard !Task.isCancelled, !stopRequested, let provider = confirmation else { return ConfirmationDecision(approved: false) }
        // The preference only applies to optional, reversible reviews. Risk,
        // third-party egress, irreversible actions and focused submissions are explicit.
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
        let logLine = request.detail == nil ? request.oneLine : request.action
        session.mark(.confirmationAsked, detail: Secrets.redact(logLine) + bound)
        events?.emit(.phase(.awaitingConfirmation))
        events?.emit(.confirmation(request))
        let decision = await provider.decide(request)
        guard !Task.isCancelled, !stopRequested else { return ConfirmationDecision(approved: false) }
        let ok = decision.approved
        session.mark(.confirmationResult, detail: ok ? (decision.excluded.isEmpty ? "yes" : "yes, \(decision.excluded.count) unticked") : "no")
        let safeConfirm = StepRecord.safeText(logLine, op: session.routeName)
        await stepLog?.record(StepRecord(session: session.id.uuidString, phrase: StepRecord.safeText(session.inputText, op: session.routeName), route: session.routeName, tier: 0,
                                         step: safeConfirm, op: "confirm", args: [:], risk: "requires_confirmation",
                                         result: ok ? "yes" : "no", summary: safeConfirm, ms: 0))
        guard !Task.isCancelled, !stopRequested else { return ConfirmationDecision(approved: false) }
        events?.emit(.phase(.acting))
        return ConfirmationDecision(approved: ok, excluded: ok ? decision.excluded : [])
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

    /// The real user touched the mouse or keyboard: wait until they have been quiet for a moment (or stop).
    private func pauseWhileUserActive(session: TraceSession) async throws {
        guard let gate = activityGate, gate.isActive else { return }
        session.mark(.userPause)
        events?.emit(.caption("Пауза"))
        while gate.isActive {
            try checkStop()
            try await Task.sleep(for: .milliseconds(50))
        }
        try checkStop()
        session.mark(.userResume)
    }

    /// Where the cursor should fly for this step, when it is known before the step runs.
    /// Steps that move the pointer themselves (the Dock or Spotlight path of «открой …»).
    private static func selfPresenting(_ step: PlanStep) -> Bool {
        if case .openApp = step.action { return true }
        return false
    }

    private func targetPoint(of step: PlanStep) -> CGPoint? {
        if let item = step.playbackTarget {
            return axHand.elementFrame(ref: item.ref).map { CGPoint(x: $0.midX, y: $0.midY) }
        }
        switch step.action {
        case .clickElementRef(let ref):
            return axHand.elementFrame(ref: ref).map { CGPoint(x: $0.midX, y: $0.midY) }
        default:
            return nil
        }
    }

    private func runStep(_ step: PlanStep, index: Int, total: Int, session: TraceSession) async throws -> HandActionResult {
        try checkStop()
        if let why = RiskTable.requestRefusal(session.inputText, action: step.action) {
            throw EngineError.refused(why)
        }
        var step = step
        if step.action.elementReference != nil, step.observation == nil { step.observation = currentObservation() }
        var input: InputTarget?
        if let id = step.needsFocusFrom {
            guard step.dependsOn.contains(id), let field = confirmedField, field.id == id else {
                throw EngineError.refused(ObservedWindow.changed)
            }
            confirmedField = nil
            step.observation = field.stamp
            input = field.input
        }
        if input == nil, case .op(let op) = step.action, InputPolicy.bindsFocus(op),
           shieldRefusal(for: step.action) == nil,
           usesLiveDesktop() || !(axHand.snapshotEngine is SwiftAXSnapshotEngine),
           let source = axHand.snapshotEngine as? any InputTargetProviding {
            input = try source.inputTarget()
        }
        try await pauseWhileUserActive(session: session)
        try checkStop()
        try input?.validate()
        // Sensitive Window Shield: a password manager or a system password sheet in front is never read or typed into.
        if let why = shieldRefusal(for: step.action) {
            session.mark(.stepFinished, detail: "\(index + 1)/\(total) shielded")
            await logStep(step, session: session, result: "shielded", summary: why, ms: 0)
            throw EngineError.refused(why)
        }
        if case .op(let op) = step.action,
           let reason = InputPolicy.refusal(op, bundle: front()?.bundleID, target: input) { throw EngineError.refused(reason) }
        // Untrusted Context Firewall: after reading third-party text, anything that carries data out asks first,
        // with the exact place and text on the card. The «да» covers this one step.
        // A typed submission and a click are reviewed below, once we can name
        // the focused window or the resolved control. Never approve just "@34".
        if runTaint.isTainted, !nativeMessage(step.action), !step.action.isElementAction,
           !InputPolicy.needsFocusedReview(step.action),
           let egress = UntrustedContextFirewall.egress(step.action, composed: runTaint.composedText) {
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
        let caption = nativeMessage(step.action) ? "Проверяю получателя в Сообщениях" : step.description
        let token = UUID()
        openSteps[token] = (index, total)
        defer { closeStep(token, session: session) }
        session.mark(.stepStarted, detail: "\(index + 1)/\(total) \(caption)")
        events?.emit(.stepStarted(index: index, total: total, caption: caption, target: targetPoint(of: step)))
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
            closeStep(token, session: session, ok: true, target: result.target, detail: "ok \(result.summary)")
            await logStep(step, session: session, result: "ok", summary: "speculative: " + result.summary, ms: 0)
            runTaint.observe(step.action)
            return result
        }
        do {
            let dispatched = try await perform(step, session: session, input: input)
            try checkStop()
            var result = try await verify(step, dispatched, session: session)
            try checkStop()
            if let snap = result.snapshot, snap == latestWindow() {
                result.readObservation = currentObservation()
            }
            runTaint.observe(step.action)
            if let u = result.undo, !runIsUndo, !runOptions.dryRun { runUndo.append(u) }
            // More steps follow a page that is still loading: the next one would act on a blank tab.
            if case .openURL = step.action, step.searchGoal == nil, index + 1 < total, urlHand.interceptor == nil, !runOptions.dryRun {
                await PageLoad.waitIfBrowser(script: scriptHand)
                try checkStop()
            }
            // The hand calls onFirstAction at dispatch. Completion is not a substitute.
            // A step reporting success alone does not imply a visible change.
            if let evidence = result.visualEvidence {
                session.mark(.visibleResult, detail: evidence.rawValue)
            }
            closeStep(token, session: session, ok: true, target: result.target, detail: "ok \(result.summary)")
            await logStep(step, session: session, result: "ok", summary: result.summary, ms: elapsedMs())
            return result
        } catch {
            if Task.isCancelled || stopRequested { throw CancellationError() }
            closeStep(token, session: session, detail: "failed \(error.localizedDescription)")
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

    private func verify(_ step: PlanStep, _ result: HandActionResult, session: TraceSession) async throws -> HandActionResult {
        let unverified = EngineError.refused("Не удалось подтвердить результат. Проверь приложение.")
        switch step.action {
        case .openApp(let app):
            guard let active = front(), active.bundleID == app.bundleID else {
                throw EngineError.refused("Не удалось подтвердить, что \(app.displayName) на переднем плане.")
            }
            // Capture before stepFinished. The user can switch apps or
            // windows while a dependent input step is still queued.
            var input: InputTarget?
            if step.bindsNextTarget {
                guard shieldRefusal(for: .captureWindowSnapshot(maxElements: 1)) == nil,
                      canObserveWindow(), active == front() else { throw EngineError.refused(ObservedWindow.changed) }
                input = try (axHand.snapshotEngine as? any InputTargetProviding)?.inputTarget()
                guard active == front() else { throw EngineError.refused(ObservedWindow.changed) }
            }
            activations[step.id] = (active, input)
            return HandActionResult(tier: result.tier, summary: result.summary, visualEvidence: .targetActive,
                                    detail: result.detail, target: result.target)
        case .openURL(let url, let app) where ["https", "http"].contains(url.scheme?.lowercased()):
            // Do not report an accepted URL as a finished search. The next
            // observation reuses this exact read without another AX traversal.
            if let goal = step.searchGoal {
                guard canObserveWindow(), goal.matches(url.absoluteString) else { throw unverified }
                try await readResults(goal, session: session)
                return HandActionResult(tier: result.tier, summary: "Открыта выдача YouTube.",
                                        visualEvidence: .targetActive, detail: "url_verified", target: result.target)
            }
            if step.observesAfterTurn && shieldRefusal(for: .captureWindowSnapshot(maxElements: 1)) != nil { return result }
            let requested = url.absoluteString
            guard let active = front(), let bundle = active.bundleID, app == nil || app?.bundleID == bundle,
                  TabDestination.allowed(requested) else { throw unverified }
            for delay in [0, 45, 100, 200, 360] {
                if delay > 0 { try await Task.sleep(for: .milliseconds(delay)) }
                try checkStop()
                guard active == front(), shieldRefusal(for: .captureWindowSnapshot(maxElements: 1)) == nil else { break }
                let observed: String?
                if let backend = runOptions.chromiumBackend {
                    let tabs = try await backend.listTabs(bundleID: bundle)
                    let first = tabs.map(\.windowIndex).min()
                    let selected = tabs.filter { $0.windowIndex == first && $0.active }
                    guard selected.count == 1, let tab = selected.first,
                          runOptions.browserScope.windowIDs?.contains(tab.windowID) != false else { break }
                    observed = tab.url
                } else if usesLiveDesktop(), let source = axHand.snapshotEngine as? any ActiveDocumentProviding {
                    observed = source.activeDocument(pid: active.pid)
                } else if !(axHand.snapshotEngine is SwiftAXSnapshotEngine), axHand.isTrusted() {
                    observed = currentPage()?.document
                } else { break }
                try checkStop()
                if let observed, active == front(), TabDestination.matches(observed, requested: requested) {
                    return HandActionResult(tier: result.tier, summary: "Открыта страница \(url.host ?? "").",
                                            visualEvidence: .targetActive, detail: "url_verified")
                }
            }
            throw EngineError.refused("Не удалось подтвердить адрес активной страницы. Проверь вкладку.")
        case .op(let op) where op.name == "fs.open_folder":
            return try await verifyFolder(try OpArgs.string(op, "path"), result)
        case .runScript(.finderOpenFolder(let path, _)):
            return try await verifyFolder(path, result)
        case .op(let op) where op.name == "ax.observe": return result
        default:
            guard result.visibleConfirmed || Self.leftChoiceOpen(result) || result.pendingElement != nil else { throw unverified }
            return result
        }
    }

    private func verifyFolder(_ path: String, _ result: HandActionResult) async throws -> HandActionResult {
        let wanted = URL(fileURLWithPath: OpArgs.expandHome(path), isDirectory: true).standardizedFileURL.path
        let active = front()
        if let active, active.bundleID == "com.apple.finder", axHand.isTrusted() {
            for delay in [0, 40, 100, 200] {
                if delay > 0 { try await Task.sleep(for: .milliseconds(delay)) }
                try checkStop()
                guard front() == active else { break }
                let raw: String?
                if usesLiveDesktop(), let source = axHand.snapshotEngine as? any ActiveDocumentProviding {
                    raw = source.activeDocument(pid: active.pid)
                } else if !(axHand.snapshotEngine is SwiftAXSnapshotEngine) {
                    raw = currentPage()?.document
                } else { break }
                if let raw, let url = URL(string: raw), url.isFileURL, ["", "localhost"].contains(url.host ?? ""),
                   url.standardizedFileURL.path == wanted, active == front() {
                    return HandActionResult(tier: result.tier, summary: result.summary, visualEvidence: .targetActive,
                                            detail: "finder_folder_verified")
                }
            }
        }
        throw EngineError.refused("Не удалось подтвердить, какая папка открыта в Finder.")
    }

    func confirmedEffect(_ observed: ElementEffect, in snapshot: WindowSnapshot) -> Bool {
        observed.confirmed(in: snapshot, current: currentObservation(), page: currentPage())
    }

    private func perform(_ step: PlanStep, session: TraceSession, input: InputTarget? = nil) async throws -> HandActionResult {
        if Self.aimsAtFront(step.action), let id = step.dependsOn.last, let activated = activations[id] {
            guard front() == activated.app else { throw EngineError.refused(ObservedWindow.changed) }
            try activated.input?.validate()
        }
        var ctx = makeContext(session: session, step: step)
        ctx.inputTarget = input
        if let seen = step.observation, !step.action.isElementAction, Self.aimsAtFront(step.action) {
            // Focus may already have changed before this step started, while
            // the provider was thinking. Validate against what it actually saw.
            guard canObserveWindow(), currentObservation() == seen,
                  shieldRefusal(for: .captureWindowSnapshot(maxElements: 1)) == nil,
                  try axHand.captureActiveWindow(maxElements: seen.limit).snapshot != nil,
                  currentObservation() == seen else { throw EngineError.refused(ObservedWindow.changed) }
            try checkStop()
        }
        try input?.validate()
        let markFirst = ctx.onFirstAction

        switch step.action {
        case .openApp(let app):
            if let current = front(), current.bundleID == app.bundleID {
                return HandActionResult(tier: .urlAndWorkspace, summary: "\(app.displayName) уже на переднем плане",
                                        visualEvidence: .targetActive)
            }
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
            guard let snap = latestWindow() else { throw HandError.noActiveWindow }
            return try await press(ref, in: snap, step: step, ctx: ctx, session: session)

        case .clickElementByName(let query, let preferredRole):
            if let translation = step.translation {
                let manual = EngineError.refused("Не нашёл однозначной команды перевода в браузере. Переведи страницу вручную.")
                guard let app = front(), let bundle = app.bundleID, catalog.app(bundleID: bundle)?.isWebBrowser == true,
                      let snapshot = try axHand.captureActiveWindow(maxElements: 200).snapshot,
                      let page = currentPage(), let document = page.document, TabDestination.allowed(document),
                      let control = translation.control(snapshot, page: page), front() == app,
                      !translation.confirmed(snapshot, page: page) else { throw manual }
                return try await press(control.ref, in: snapshot, query: query, step: step, ctx: ctx, session: session)
            }
            return try await clickFind(OpCall("ax.click_name", ["query": query, "role": preferredRole ?? ""]),
                                       step: step, ctx: ctx, session: session)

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
            // Tool arguments cannot mint a gate or supply arbitrary pre-approved ids.
            let steps = step.consentSteps
            guard !steps.isEmpty, Set(steps.map(\.id)).count == steps.count,
                  !steps.contains(where: { riskPolicy.classify($0.action) == .forbidden }) else {
                throw EngineError.refused("Не удалось проверить состав команды.")
            }
            let request = ConfirmationRequest(action: step.description, items: steps.map(\.description))
            let scope = consentScope(for: steps.filter { !requiresLocalReview($0.action) })
            guard confirmation != nil else { throw EngineError.requiresConfirmation(request.oneLine) }
            guard await askConfirmation(request, session: session, scope: scope) else { throw EngineError.declined(request.oneLine) }
            try checkStop()
            runConsent.formUnion(scope)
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
            let group = prev.steps.filter { !requiresLocalReview($0.action) }
            if prev.declaredRisk == .requiresConfirmation, !group.isEmpty {
                let request = ConfirmationRequest(action: group.map(\.description).joined(separator: ", "))
                let scope = consentScope(for: group)
                guard confirmation != nil else { throw EngineError.requiresConfirmation(request.oneLine) }
                guard await askConfirmation(request, session: session, scope: scope) else { throw EngineError.declined(request.oneLine) }
                runConsent.formUnion(scope)
            }
            var results: [HandActionResult] = []
            for (i, st) in prev.steps.enumerated() {
                try checkStop()
                guard riskPolicy.classify(st.action) != .forbidden else { throw EngineError.forbidden(st.description) }
                if case .runScript = st.action, riskPolicy.classify(st.action) == .requiresConfirmation,
                   prev.declaredRisk != .requiresConfirmation {
                    let request = ConfirmationRequest(action: st.description)
                    guard confirmation != nil else { throw EngineError.requiresConfirmation(request.oneLine) }
                    guard await askConfirmation(request, session: session) else { throw EngineError.declined(request.oneLine) }
                }
                // Repeat uses today's focus, risk, taint and effect checks just like a new request.
                let r = try await runStep(st, index: i, total: prev.steps.count, session: session)
                results.append(r)
            }
            return HandActionResult(tier: .urlAndWorkspace, summary: "Повторено: " + prev.routeName, reply: results.last(where: { $0.reply != nil })?.reply)
        case "telegram.draft", "telegram.send":
            guard let message = step.message, message.send == (call.name == "telegram.send") else {
                throw EngineError.refused(ChatObservation.manual)
            }
            return try await compose(message, ctx: ctx, session: session)
        case "ax.snapshot":
            return try await perform(PlanStep(id: step.id, action: .captureWindowSnapshot(maxElements: Int(call.args["max"] ?? "") ?? 300), description: step.description), session: session)
        case "ax.play_result":
            // No tool argument can name a target. The local router has a
            // search goal, the model and barge-in have a validated selection.
            let chosen = step.playbackTarget ?? step.searchGoal.flatMap { goal in
                playbackResults?.goal == goal ? playbackPick(goal.ordinal) : nil
            }
            guard let item = chosen, item.expiresAt > .now,
                  let snap = latestWindow(), item.observation == currentObservation() else {
                throw EngineError.refused("Нужна свежая выдача поиска.")
            }
            var selection = step
            selection.observation = item.observation
            selection.playbackTarget = item
            return try await press(item.ref, in: snap, step: selection, ctx: ctx, session: session)
        case "ax.observe":
            return try await observeAfterAction(call, step: step, session: session)
        case "ax.click_ref":
            guard let r = Int(call.args["ref"] ?? "") else { throw HandError.actionFailed("Нет номера элемента") }
            guard let snap = latestWindow() else { throw HandError.noActiveWindow }
            return try await press(r, in: snap, step: step, ctx: ctx, session: session)
        case "ax.click_name":
            return try await clickFind(OpCall("ax.click_name", ["query": call["name"] ?? "", "role": call["role"] ?? ""]),
                                       step: step, ctx: ctx, session: session)
        case "ax.click_find":
            return try await clickFind(call, step: step, ctx: ctx, session: session)
        default:
            break
        }

        guard let handler = registry.handler(for: call.name) else {
            throw HandError.unsupported("Операция недоступна: \(call.name)")
        }

        let before = front()
        if let reason = InputPolicy.refusal(call, bundle: before?.bundleID, target: ctx.inputTarget) {
            throw EngineError.refused(reason)
        }
        var focused = InputPolicy.review(call, app: before, target: ctx.inputTarget)
        if let reason = runTaint.reasonLine, var card = focused {
            card.action += "\n" + reason
            if call.name == "keys.press", InputPolicy.isSubmission(call) {
                card.detail = runTaint.composedText.map { "Проверь поле перед нажатием. Последний ввод\n" + $0 }
                    ?? "Проверь, что сейчас в поле."
            }
            focused = card
        }
        if call.name == "msg.send", let sender = handler as? any MessageAddressResolving {
            guard MessageAddress.requested(session.inputText), let to = call["to"], !to.isEmpty,
                  let text = call["text"], !text.isEmpty, text.count <= 1_000,
                  let address = try await sender.address(for: to, context: ctx) else {
                throw EngineError.refused(MessageAddress.manual)
            }
            try checkStop()
            ctx.reviewedAddress = address
            let reason = runTaint.reasonLine.map { $0 + "\n" } ?? ""
            focused = ConfirmationRequest(action: reason + "Отправить в Сообщениях", recipient: to + " · " + address, detail: text)
        }
        var request: ConfirmationRequest?
        switch try await handler.preflight(call, context: ctx) {
        case .proceed: break
        case .refuse(let why): throw EngineError.refused(why)
        case .confirm(let r): request = r
        }
        try checkStop()
        try ctx.inputTarget?.validate()
        request = focused ?? request
        if request == nil, RiskTable.classify(call) == .requiresConfirmation {
            request = ConfirmationRequest(action: step.description)
        }
        // Already on the card the user said «да» to: exactly this step, these arguments, the same app in front.
        // A reviewed list (tabs, windows) is always shown again: the «да» is bound to the exact items on it.
        let covered = focused == nil && request?.reviewedTargets == nil && runConsent.consume(
            stepID: step.id, action: call.name, args: call.args, front: front())
        if let asked = request, !covered {
            guard confirmation != nil else { throw EngineError.requiresConfirmation(asked.oneLine) }
            let explicit = focused != nil || RiskTable.classify(call) != .reversible ||
                InputPolicy.bindsFocus(call) || runTaint.isTainted
            let decision = await askDecision(asked, session: session, explicit: explicit)
            guard decision.approved else { throw EngineError.declined(asked.oneLine) }
            try checkStop()
            // Items unticked on the card stay as they are: the op gets only what was left ticked.
            if !decision.excluded.isEmpty {
                guard let remaining = asked.removing(decision.excluded) else { throw EngineError.declined(asked.oneLine) }
                request = remaining
            }
        }
        try checkStop()
        if InputPolicy.bindsFocus(call) {
            guard before == front(), shieldRefusal(for: step.action) == nil else { throw EngineError.refused(ObservedWindow.changed) }
            try ctx.inputTarget?.validate()
        }
        if let address = ctx.reviewedAddress, let sender = handler as? any MessageAddressResolving {
            guard let to = call["to"], try await sender.address(for: to, context: ctx) == address else {
                throw EngineError.refused("Адрес получателя изменился. Ничего не отправлено.")
            }
            try checkStop()
        }
        ctx.confirmed = covered || request != nil
        ctx.reviewedTargets = request?.reviewedTargets
        return try await handler.perform(call, context: ctx)
    }

    private var repeatablePlan: ExecutionPlan?

    /// click_element / focus_and_paste found several equal elements and pressed none of them (see `clickFind`).
    static func leftChoiceOpen(_ r: HandActionResult) -> Bool { r.detail?.hasPrefix("ambiguous") == true }

    /// Only internal code can attach this observation to a model step. Screen text cannot mint a binding.
    func currentObservation() -> ObservedWindow? {
        guard let snapshot = latestWindow() else { return nil }
        let active = front()
        if let bundle = active?.bundleID, let expected = snapshot.bundleID,
           bundle.caseInsensitiveCompare(expected) != .orderedSame { return nil }
        return ObservedWindow(snapshot, engine: axHand.snapshotEngine, front: active)
    }

    func usesLiveDesktop() -> Bool {
        axHand.snapshotEngine is SwiftAXSnapshotEngine && urlHand.interceptor == nil && frontResolver == nil && !runOptions.dryRun
    }

    /// Re-resolve neither the name nor the ordinal after an await. Refresh once and require
    /// the same app, window, revision, ref, semantic role, label and focus before pressing.
    private func press(_ ref: Int, in snap: WindowSnapshot, query: String? = nil, focus: Bool = false,
                       step: PlanStep, ctx: ExecContext, session: TraceSession) async throws -> HandActionResult {
        try checkStop()
        guard let target = snap.elements.first(where: { $0.ref == ref }),
              snap.elements.filter({ $0.ref == ref }).count == 1,
              target.axRole != "AXSecureTextField",
              target.states.allSatisfy({ !["disabled", "защищено", "недоступно"].contains($0) }),
              let observed = currentObservation(), observed == (step.observation ?? observed),
              observed == ObservedWindow(snap, engine: axHand.snapshotEngine, front: front()) else {
            throw EngineError.refused(ObservedWindow.changed)
        }
        let field = AXRoleMapper.textInputRoles.contains(target.axRole)
        if focus && !field {
            throw EngineError.refused("Не нашёл однозначного поля ввода.")
        }
        let label = target.title
        if TelegramIntent.handles(snap.bundleID), !focus, InputPolicy.rawSend(label) || InputPolicy.rawSend(query ?? "") {
            throw EngineError.refused(InputPolicy.manual)
        }
        // A web page controls its ARIA roles. A heading or tab can run
        // arbitrary code on activation. Only native navigation gets the
        // role exemption, even if the web area has no readable URL.
        let page = currentPage()
        let browser = snap.bundleID.flatMap { catalog.app(bundleID: $0) }?.isWebBrowser == true
        let web = page?.webContent.contains(ref) == true || (browser && page?.browserControls.contains(ref) != true)
        let riskRole = web && !focus ? "AXButton" : target.axRole
        if RiskTable.humanOnly(label: label, role: riskRole, context: snap.windowTitle) ||
            RiskTable.humanOnly(label: query ?? "", role: riskRole, context: snap.windowTitle) {
            // A local handoff can point to the exact requested control, but
            // never suggest a different purchase or display model prose.
            if let query, query.caseInsensitiveCompare(label) == .orderedSame,
               session.inputText.localizedCaseInsensitiveContains(label),
               !label.isEmpty, let frame = target.frame, !frame.isEmpty,
               currentObservation() == observed, !Task.isCancelled, !stopRequested {
                events?.emit(.sticker(text: InputPolicy.human, near: frame))
            }
            throw EngineError.refused(InputPolicy.human)
        }
        let actual = RiskTable.clickRequest(label: label, axRole: riskRole)
        let review = reviewedClicks.removeValue(forKey: step.id)
        if let review {
            guard review.ref == ref, review.observation == observed else { throw EngineError.refused(ObservedWindow.changed) }
        }
        if !focus, let reason = runTaint.reasonLine, let text = runTaint.composedText {
            let place = [snap.appName, snap.windowTitle].filter { !$0.isEmpty }.joined(separator: " — ")
            guard !label.isEmpty else { throw EngineError.refused(ObservedWindow.changed) }
            let card = ConfirmationRequest(action: "Нажать «\(label)»\n" + reason, recipient: place,
                                           detail: "Проверь поле перед нажатием. Последний ввод\n" + text)
            guard confirmation != nil else { throw EngineError.requiresConfirmation(card.oneLine) }
            guard await askConfirmation(card, session: session) else { throw EngineError.declined(card.oneLine) }
        } else if review == nil, let request = actual ?? RiskTable.clickRequest(label: query ?? "", axRole: riskRole) {
            let card = ConfirmationRequest(action: request.action, recipient: snap.appName, detail: label)
            guard confirmation != nil else { throw EngineError.requiresConfirmation(card.oneLine) }
            guard await askConfirmation(card, session: session) else { throw EngineError.declined(card.oneLine) }
        }
        try checkStop()
        guard shieldRefusal(for: step.action) == nil, observed == currentObservation() else {
            throw EngineError.refused(ObservedWindow.changed)
        }
        _ = try axHand.captureActiveWindow(maxElements: observed.limit)
        try checkStop()
        guard currentObservation() == observed else { throw EngineError.refused(ObservedWindow.changed) }
        if let desired = step.playbackTarget {
            guard !focus, desired.ref == ref, desired.observation == observed, desired.expiresAt > .now,
                  target.axRole == "AXLink", let page = currentPage(), page.videos[ref] == desired.id,
                  page.onPage(target) else { throw EngineError.refused(ObservedWindow.changed) }
            playbackResults = nil
        }
        let effect = ElementEffect(control: target, window: observed, title: snap.windowTitle, page: currentPage())
        let native = field ? (axHand.snapshotEngine as? SwiftAXSnapshotEngine) : nil
        let focusProbe = native?.focusProbe(ref: ref)
        let beforeDocument = field || step.translation != nil ? currentPage()?.document : nil
        var result = try axHand.act(ref: ref, expected: observed.identity, focus: focus, onFirstAction: ctx.onFirstAction)
        if let translation = step.translation {
            for attempt in 0..<5 {
                if attempt > 0 { try await waitForWindowChange(limit: .milliseconds(250)) }
                try checkStop()
                guard front()?.pid == observed.pid, shieldRefusal(for: step.action) == nil,
                      let after = try axHand.captureActiveWindow(maxElements: 200).snapshot,
                      after.bundleID == observed.bundle, observed.identity?.window == currentObservation()?.identity?.window,
                      let original = beforeDocument, currentPage()?.document == original else { break }
                if translation.confirmed(after, page: currentPage()) {
                    try checkStop()
                    let message = "Страница переведена на \(translation.language)."
                    events?.emit(.caption(message))
                    return HandActionResult(tier: .accessibility, summary: message, visualEvidence: .targetActive, target: result.target)
                }
            }
            throw EngineError.refused("Браузер не подтвердил перевод страницы. Проверь язык.")
        }
        if let desired = step.playbackTarget {
            let live = usesLiveDesktop()
            let began = ContinuousClock.now
            var timeout: Duration = live ? .seconds(8) : .milliseconds(920)
            var timeline = PlayerTimeline()
            var delay = 0
            while began.duration(to: .now) < timeout {
                if delay > 0 { try await Task.sleep(for: .milliseconds(delay)) }
                delay = min(250, delay * 2 + 50)
                try checkStop()
                guard front()?.pid == observed.pid, shieldRefusal(for: step.action) == nil,
                      let after = try axHand.captureActiveWindow(maxElements: 160).snapshot,
                      after.bundleID == observed.bundle, observed.identity?.window == currentObservation()?.identity?.window
                else { throw EngineError.refused(ObservedWindow.changed) }
                let page = currentPage()
                if let document = page?.document, let id = PlaybackGoal.videoID(document), id != desired.id { break }
                if live, page?.playerAd == true { timeout = .seconds(35) }
                if desired.isPlaying(after, page: page, current: currentObservation()) {
                    if live || page?.playerPosition != nil {
                        guard timeline.advanced(position: page?.playerPosition, at: began.duration(to: .now)) else { continue }
                    }
                    try checkStop()
                    let summary = "Играет ролик №\(desired.ordinal)."
                    events?.emit(.caption(summary))
                    return HandActionResult(tier: result.tier, summary: summary, visualEvidence: .targetActive,
                                            detail: "player_verified", snapshot: step.observesAfterTurn ? after : nil,
                                            reply: target.title.isEmpty ? summary : "Играет «\(target.title.prefix(120))».",
                                            target: result.target)
                }
                timeline = PlayerTimeline()
            }
            throw EngineError.refused("Не удалось подтвердить воспроизведение выбранного ролика.")
        }
        // A model turn will verify the intended goal from its observation. For local
        // navigation check the specific control or a transition in this window here.
        if step.observesAfterTurn && !focus && !field {
            result.pendingElement = effect
            return result
        }
        for attempt in 0...1 {
            try checkStop()
            if attempt > 0 { try await waitForWindowChange() }
            guard observed.pid == front()?.pid, shieldRefusal(for: step.action) == nil,
                  let after = try axHand.captureActiveWindow(maxElements: observed.limit).snapshot,
                  after.bundleID == observed.bundle, observed.identity?.window == currentObservation()?.identity?.window
            else { break }
            if effect.confirmed(in: after, current: currentObservation(), page: currentPage(), focus: field) {
                if field {
                    let input = try native?.inputTarget()
                    guard let stamp = currentObservation(), after.windowTitle == snap.windowTitle,
                          currentPage()?.document == beforeDocument, focusProbe?() != false,
                          after.elements.filter({ $0.states.contains("фокус") }).count == 1 else {
                        throw EngineError.refused(ObservedWindow.changed)
                    }
                    confirmedField = (step.id, stamp, input)
                }
                return HandActionResult(tier: result.tier, summary: result.summary, visualEvidence: .targetActive,
                                        detail: result.detail, target: result.target)
            }
        }
        throw EngineError.refused("Приложение не подтвердило изменение. Проверь окно.")
    }

    private func clickFind(_ call: OpCall, step: PlanStep, ctx: ExecContext, session: TraceSession) async throws -> HandActionResult {
        let query = (call["query"] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { throw HandError.actionFailed("Не сказано, что нажать") }
        let role = call["role"].flatMap { $0.isEmpty ? nil : $0 }
        let waiting = call["wait"] == "1"
        let initialPID = front()?.pid
        var originalWindow: UUID?
        for attempt in 0..<(waiting ? 3 : 1) {
            try checkStop()
            guard front()?.pid == initialPID, shieldRefusal(for: step.action) == nil else { throw EngineError.refused(ObservedWindow.changed) }
            let read = try axHand.captureActiveWindow(maxElements: step.observation?.limit ?? 300)
            guard let snap = read.snapshot else { throw HandError.noActiveWindow }
            let window = currentObservation()?.identity?.window
            if attempt > 0, window != originalWindow { throw EngineError.refused(ObservedWindow.changed) }
            originalWindow = window
            switch ElementFinder.decide(query, role: role, in: snap.elements) {
            case .unique(let ref):
                session.mark(.snapshotCollected, detail: "engine=\(snap.engineName) elements=\(snap.elements.count) find @\(ref)")
                return try await press(ref, in: snap, query: query, focus: call["focus"] == "1",
                                       step: step, ctx: ctx, session: session)
            case .ambiguous(let refs):
                guard call.name == "ax.click_find" else { throw EngineError.refused("Несколько совпадений. Уточни, какое нажать.") }
                runTaint.mark("содержимое окна")
                let lines = refs.compactMap { r in snap.elements.first { $0.ref == r }?.formattedLine }
                return HandActionResult(tier: .accessibility, summary: "Несколько вариантов «\(query)»: \(refs.count)", visibleConfirmed: false,
                                        detail: "ambiguous: several elements fit «\(query)»; call click with one ref\n" + lines.joined(separator: "\n"),
                                        snapshot: snap)
            case .none:
                if !waiting || attempt == 2 { break }
                try await waitForWindowChange()
            }
        }
        if call.name == "ax.click_name", let combo = FallbackTable.shortcut(forLabel: query),
           RiskTable.clickRequest(label: query) == nil, front()?.pid == initialPID, step.observation == nil {
            return try await performOp(OpCall("keys.press", ["combo": combo]), step: step, ctx: ctx, session: session)
        }
        throw HandError.elementNotFound(query)
    }

    /// No pasteboard, simulated Return, global click or retry. A matching outgoing
    /// item is evidence that this chat accepted the message, not a delivery receipt.
    private func compose(_ intent: TelegramIntent, ctx: ExecContext, session: TraceSession) async throws -> HandActionResult {
        guard let surface = axHand.snapshotEngine as? any ChatComposer,
              let active = front(), TelegramIntent.handles(active.bundleID), axHand.isTrusted(),
              !intent.text.isEmpty, intent.text.count <= 1_000,
              TypedTextGuard.payloadRefusal(for: intent.text) == nil,
              !intent.text.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) else {
            throw EngineError.refused(ChatObservation.manual)
        }
        let changed = EngineError.refused(ChatObservation.changed)
        func read() throws -> (WindowSnapshot, ObservedWindow) {
            try checkStop()
            guard front()?.pid == active.pid, axHand.isTrusted(),
                  shieldRefusal(for: .captureWindowSnapshot(maxElements: 1)) == nil,
                  let snap = try axHand.captureActiveWindow(maxElements: 300).snapshot,
                  snap.bundleID == active.bundleID, let stamp = currentObservation(), stamp.pid == active.pid else { throw changed }
            return (snap, stamp)
        }
        func inspect() throws -> ChatObservation {
            let (snap, stamp) = try read()
            return try ChatObservation(intent, snapshot: snap, stamp: stamp, surface: surface)
        }
        let (before, origin) = try read()
        let recipient = try ChatObservation.recipient(intent, in: before)
        if !recipient.states.contains("выбрана") {
            let (again, current) = try read()
            guard current == origin, try ChatObservation.recipient(intent, in: again) == recipient else { throw changed }
            try checkStop()
            _ = try axHand.act(ref: recipient.ref, expected: current.identity, onFirstAction: ctx.onFirstAction)
            try await waitForWindowChange()
        }
        let initial = try inspect()
        guard origin.identity?.window == initial.stamp.identity?.window, initial.row.title == recipient.title else { throw changed }
        guard initial.value.text.isEmpty || initial.value.text.utf8.elementsEqual(intent.text.utf8) else {
            throw EngineError.refused("В чате уже есть другой черновик. Я его сохранил без изменений.")
        }
        if intent.send {
            let card = ConfirmationRequest(action: "Отправить сообщение в Telegram", recipient: initial.row.title, detail: intent.text)
            guard confirmation != nil else { throw EngineError.requiresConfirmation(card.oneLine) }
            let answer = await askDecision(card, session: session, explicit: true)
            try checkStop()
            guard answer.approved else { throw EngineError.declined(card.oneLine) }
        }
        let ready = try inspect()
        guard ready == initial, let identity = ready.stamp.identity else { throw changed }
        if ready.value.text.isEmpty {
            try checkStop()
            ctx.markFirst()
            try surface.insertDraft(intent.text, ref: ready.field.ref, identity: identity)
        }
        var draft = try inspect()
        if draft.value.text.isEmpty, draft.sameChat(as: ready) {
            try await waitForWindowChange()
            draft = try inspect()
        }
        guard draft.sameChat(as: ready), draft.value.text.utf8.elementsEqual(intent.text.utf8),
              let written = draft.stamp.identity else { throw changed }
        if !intent.send {
            events?.emit(.caption("Черновик в Telegram готов."))
            return HandActionResult(tier: .accessibility, summary: "Черновик готов. Сообщение не отправлено.", visualEvidence: .targetActive)
        }
        guard let send = draft.sendRef else {
            throw EngineError.refused("Черновик готов. Не нашёл однозначной кнопки отправки. Отправь вручную.")
        }
        let old = try surface.outgoingCount(matching: intent.text, identity: written)
        try checkStop()
        _ = try axHand.act(ref: send, expected: written, onFirstAction: ctx.onFirstAction) {
            let confirmed = try inspect()
            guard confirmed == draft, confirmed.value.text.utf8.elementsEqual(intent.text.utf8) else { throw changed }
        }
        for delay in [0, 70, 180, 400] {
            if delay > 0 { try await Task.sleep(for: .milliseconds(delay)) }
            try checkStop()
            guard let now = try? inspect(), now.sameChat(as: draft), let current = now.stamp.identity else { break }
            if now.value.text.isEmpty, let count = try? surface.outgoingCount(matching: intent.text, identity: current), count == old + 1 {
                try checkStop()
                let result = "В чате появилось исходящее сообщение."
                events?.emit(.caption(result))
                return HandActionResult(tier: .accessibility, summary: result, visualEvidence: .targetActive)
            }
        }
        throw EngineError.refused("Не удалось подтвердить отправку. Проверь чат. Повторно не отправляю.")
    }

    private func currentPage() -> BrowserObservation? {
        (axHand.snapshotEngine as? any BrowserObservationSource)?.browserObservation()
    }

    func playbackPick(_ ordinal: Int) -> PlaybackTarget? {
        guard activeSession != nil, !stopRequested, let item = playbackResults?.pick(ordinal),
              item.observation == currentObservation() else { return nil }
        return item
    }

    func playbackCorrection(_ text: String) -> ExecutionPlan? {
        guard let n = PlaybackIntent.ordinal(text), n.correction, let item = playbackPick(n.index) else { return nil }
        return ExecutionPlan(inputText: text, routeName: "playback.correction", confidence: 1, steps: [item.step()])
    }

    func missingSelection(_ text: String) async -> ExecutionOutcome {
        let session = TraceSession(inputText: text)
        let question = "Какую выдачу использовать для выбора ролика?"
        events?.emit(.caption(question))
        let trace = session.finish(status: .failed, error: question)
        await persist(trace)
        return ExecutionOutcome(trace: trace, plan: nil, stepResults: [], snapshot: nil, reply: question)
    }

    private func readResults(_ goal: PlaybackGoal, session: TraceSession) async throws {
        let pid = front()?.pid
        var window: UUID?
        let began = ContinuousClock.now
        let live = usesLiveDesktop()
        var readiness = VideoResultReadiness()
        var delay = 0
        let deadline: Duration = live ? .seconds(9) : .milliseconds(810)
        while began.duration(to: .now) < deadline {
            if delay > 0 { try await Task.sleep(for: .milliseconds(delay)) }
            delay = min(250, delay * 2 + 40)
            try checkStop()
            guard front()?.pid == pid, shieldRefusal(for: .captureWindowSnapshot(maxElements: 1)) == nil,
                  let snap = try axHand.captureActiveWindow(maxElements: 300).snapshot,
                  let stamp = currentObservation(), goal.app == nil || snap.bundleID == goal.app?.bundleID,
                  window == nil || stamp.identity?.window == window else { throw EngineError.refused(ObservedWindow.changed) }
            window = stamp.identity?.window
            let page = currentPage()
            let results = PlaybackResults(goal: goal, snapshot: snap, page: page, stamp: stamp)
            let selected = results?.pick(goal.ordinal)
            let ready = !live || readiness.ready(id: selected?.id, page: page, at: began.duration(to: .now))
            if ready, let results, selected != nil {
                try checkStop()
                playbackResults = results
                session.mark(.snapshotCollected, detail: "video results=\(results.items.count)")
                return
            }
            // Before navigation commits, the old tab can still be visible.
            if let doc = page?.document, let url = URL(string: doc), url.host != nil, !goal.matches(doc),
               !live || began.duration(to: .now) >= .seconds(2) { break }
        }
        throw EngineError.refused("Не удалось однозначно выбрать ролик в этой выдаче.")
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
        if let goal = step.searchGoal {
            guard shieldRefusal(for: .captureWindowSnapshot(maxElements: 1)) == nil,
                  playbackResults?.goal == goal, let item = playbackPick(goal.ordinal), let snap = latestWindow() else {
                throw EngineError.refused(ObservedWindow.changed)
            }
            return HandActionResult(tier: .accessibility, summary: "Найдены ролики",
                                    detail: "result @\(item.ref)", snapshot: snap)
        }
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

    /// Pair the prompt and its scope before cleanup, model startup or any
    /// other suspension can replace the reference table.
    func modelWindow(for text: String, adopting early: SpeculativeRecord? = nil) -> ModelWindow? {
        guard !Task.isCancelled, canObserveWindow(),
              shieldRefusal(for: .captureWindowSnapshot(maxElements: 1)) == nil else { return nil }
        let prepared = early.flatMap { adoptSpeculativeRead($0) }
        let snapshot: WindowSnapshot?
        if let prepared { snapshot = prepared }
        else {
            guard ModelPrompt.isAboutScreen(text) else { return nil }
            snapshot = try? axHand.captureActiveWindow(maxElements: 300).snapshot
        }
        guard let snapshot, snapshot == latestWindow(), let observed = currentObservation() else { return nil }
        return ModelWindow(text: snapshot.formattedText, observation: observed, adopted: prepared != nil)
    }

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
        guard usesLiveDesktop() else { try checkStop(); return }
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

    // MARK: consent: what one «да» covers

    public static let undoRoute = "agent.undo"

    /// Steps that act on whatever is in front: keys, a paste, a click, the front app's menu.
    static func aimsAtFront(_ action: StepAction) -> Bool {
        switch action {
        case .clickElementRef, .clickElementByName: return true
        case .op(let c):
            if c.name == "menu.click" || c.name == "win.action" || c.name == "win.close_all" { return (c.args["app"] ?? "front") == "front" }
            return ["keys.press", "keys.type", "keys.scroll", "keys.click_at", "text.paste", "ax.click_ref", "ax.click_name", "ax.click_find",
                    "ax.play_result", "sel.replace", "sel.append"].contains(c.name)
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
        return [ConsentToken(stepID: step.id, action: name, args: args, target: target)]
    }

    private func consentScope(for steps: [PlanStep]) -> ConsentScope {
        ConsentScope(steps.enumerated().flatMap { i, st in consentTokens(for: st, index: i, in: steps) })
    }

    private static func resolvedRef(_ action: StepAction, in snapshot: WindowSnapshot) -> Int? {
        if let ref = action.elementReference { return ref }
        let (op, args) = describe(action)
        guard op == "ax.click_name" || op == "ax.click_find", let q = args["name"] ?? args["query"],
              case .unique(let ref) = ElementFinder.decide(q, role: args["role"], in: snapshot.elements) else { return nil }
        return ref
    }

    /// The card lines for every risky step of a plan, and what the «да» covers. A declared plan risk covers all steps.
    private func consentPlan(_ plan: ExecutionPlan, declared: Bool) -> (items: [ConsentItem], scope: ConsentScope) {
        var items: [ConsentItem] = []
        var scope = ConsentScope()
        for (i, st) in plan.steps.enumerated() {
            var risky = false
            if st.message != nil || requiresLocalReview(st.action) { continue }
            if riskPolicy.classify(st.action) == .requiresConfirmation {
                risky = true
                items.append(ConsentItem(stepID: st.id, description: st.description, target: humanTarget(st, index: i, in: plan.steps)))
            }
            // A mixed plan may include an already observed button on its one card.
            // Unknown or ambiguous controls can only be reviewed at the point of use.
            if plan.steps.count > 1, st.action.isElementAction, let snapshot = latestWindow(),
               let observation = currentObservation(), let ref = Self.resolvedRef(st.action, in: snapshot),
               let el = snapshot.elements.first(where: { $0.ref == ref }),
               !RiskTable.humanOnly(label: el.title, role: el.axRole, context: snapshot.windowTitle),
               let request = RiskTable.clickRequest(label: el.title, axRole: el.axRole) {
                risky = true
                reviewedClicks[st.id] = (ref, observation)
                items.append(ConsentItem(stepID: st.id, description: request.action, target: humanTarget(st, index: i, in: plan.steps)))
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

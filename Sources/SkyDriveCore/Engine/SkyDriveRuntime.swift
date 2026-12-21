import AppKit
import Foundation

/// High-level runtime facade tying Setup, Store, Router, Hands, Engine, and Trace together.
public final class SkyDriveRuntime: Sendable {
    public let catalog: AppCatalog
    public let router: CommandRouter
    public let engine: ExecutionEngine
    public let traceRecorder: TraceRecorder
    public let store: SQLiteStore?
    public let axHand: AccessibilityHand
    public let scriptHand: ScriptHand
    public let library: CommandLibrary?
    let voiceRoutines: VoiceRoutines?
    /// Where «да» comes from: voice, Enter, the card's button.
    public let broker = ConfirmationBroker()
    public let memory: PlanMemory?
    public let stepLog: StepLog?
    /// The latest command was spoken: the app turns the microphone on for the answer to a question.
    private struct State {
        var lastRunWasVoice = false
        var modelAgent: ModelAgent?
        var eventSink: (any AgentEventSink)?
    }
    private let state = Guarded(State())
    public private(set) var lastRunWasVoice: Bool {
        get { state.withLock { $0.lastRunWasVoice } }
        set { state.withLock { $0.lastRunWasVoice = newValue } }
    }
    public private(set) var modelAgent: ModelAgent? {
        get { state.withLock { $0.modelAgent } }
        set { state.withLock { $0.modelAgent = newValue } }
    }
    private var eventSink: (any AgentEventSink)? {
        get { state.withLock { $0.eventSink } }
        set { state.withLock { $0.eventSink = newValue } }
    }
    private let routeMemo = RouteMemo<ExecutionPlan?>()

    /// The router's plan for `text`, worked out once: the voice loop's preview of the last words and the final run
    /// share it, and a miss is not routed a second time.
    public func routeOnce(_ text: String) -> ExecutionPlan? {
        routeMemo.value(text, policy: router.policy.simpleOnly ? "simple" : "all") { router.route($0) }
    }

    /// Only used to preview speech. The final pass still checks context and permissions.
    func previewSpeech(_ raw: String) -> ExecutionPlan? {
        guard !SpeechTextProcessor.isAddressOnly(raw) else { return nil }
        let command = SpeechTextProcessor.withoutAddress(raw)
        if let request = SceneRequest.parse(command) {
            return request.plan(command, hasModel: modelAgent != nil)
        }
        return voiceRoutines?.previewInvocation(command) ?? routeOnce(command)
    }

    public init(
        catalog: AppCatalog,
        store: SQLiteStore?,
        traceRecorder: TraceRecorder,
        snapshotEngine: any WindowSnapshotEngine = SwiftAXSnapshotEngine(),
        library: CommandLibrary? = CommandLibrary.load(knownOps: OpRegistry.allKnownOps),
        stepLogURL: URL? = nil,
        registry: OpRegistry = .standard,
        routineStore: RoutineStore? = nil
    ) {
        self.memory = store.map { PlanMemory(store: $0) }
        self.stepLog = stepLogURL.map { StepLog(url: $0) }
        self.catalog = catalog
        self.store = store
        self.traceRecorder = traceRecorder
        self.library = library
        self.voiceRoutines = routineStore.map { VoiceRoutines(store: $0, catalog: catalog) }
        self.router = CommandRouter(catalog: catalog, library: library)
        self.axHand = AccessibilityHand(snapshotEngine: snapshotEngine)
        self.scriptHand = ScriptHand()
        self.engine = ExecutionEngine(
            urlHand: URLWorkspaceHand(),
            scriptHand: scriptHand,
            axHand: axHand,
            riskPolicy: RiskPolicy(),
            traceRecorder: traceRecorder,
            store: store,
            catalog: catalog,
            tables: library?.tables ?? .empty,
            registry: registry,
            confirmation: broker,
            stepLog: stepLog
        )
    }

    public static func bootstrap(
        databasePath: String = SQLiteStore.defaultDatabasePath(),
        traceLogURL: URL? = TraceRecorder.defaultLogURL(),
        rescanApps: Bool = true,
        stepLogURL: URL? = StepLog.defaultURL(),
        includeUserCommands: Bool = true,
        scanProgress: (@Sendable (_ done: Int, _ total: Int) -> Void)? = nil
    ) async -> SkyDriveRuntime {
        let store = try? SQLiteStore(path: databasePath)
        let scanner = AppScanner()
        let catalog: AppCatalog

        if !rescanApps, let store, let cached = try? await store.loadApps(), !cached.isEmpty {
            // A new build may add spoken aliases. Reuse the scan without freezing yesterday's vocabulary.
            catalog = AppCatalog(entries: cached.map(AppScanner.withCurrentAliases))
        } else {
            catalog = scanner.scan(progress: scanProgress)
            if let store {
                try? await store.saveApps(catalog.entries)
            }
        }

        let recorder = TraceRecorder(logFileURL: traceLogURL)
        let runtime = SkyDriveRuntime(catalog: catalog, store: store, traceRecorder: recorder,
                                      library: .load(includeUser: includeUserCommands, knownOps: OpRegistry.allKnownOps),
                                      stepLogURL: stepLogURL, routineStore: includeUserCommands ? RoutineStore() : nil)
        if UserDefaults.standard.bool(forKey: "skydrive.dryRun") { await runtime.setDryRun(true, persist: false) }

        // Pre-compile common Finder/system scripts so Tier 2 execution stays in single-digit milliseconds.
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        await runtime.scriptHand.warmUp([
            .finderOpenFolder(path: "\(home)/Downloads", displayName: "Загрузки"),
            .finderOpenFolder(path: "\(home)/Desktop", displayName: "Рабочий стол"),
            .finderOpenFolder(path: "\(home)/Documents", displayName: "Документы"),
            .finderNewWindow,
            .finderFrontFolderPath,
            .finderStartupDiskName,
            .getSystemVolume,
            .getFrontmostAppName,
        ])

        return runtime
    }

    /// Reads the disk for apps again. The list is saved for the next start when it differs from the one in use.
    /// Returns true when it differs. Runs off the caller's thread; nothing in this runtime changes.
    public func rescanApplicationsIfChanged() async -> Bool {
        func signature(_ e: AppEntry) -> String { e.bundleID + "|" + e.appURL.path + "|" + e.localizedName }
        let known = Set(catalog.entries.map(signature))
        let fresh: [AppEntry] = await Task.detached(priority: .utility) { AppScanner().scan(progress: nil).entries }.value
        guard Set(fresh.map(signature)) != known, !fresh.isEmpty else { return false }
        if let store { try? await store.saveApps(fresh) }
        return true
    }

    // MARK: model

    /// Builds the model path from the saved settings and the Keychain; returns false when there is no key to use.
    /// With a second service set up, the two work as one: the second takes over on a limit or an outage.
    @discardableResult
    public func configureModel(settings: ModelSettings = .load()) -> Bool {
        guard settings.providerEnabled, library != nil else { modelAgent?.cancel(); modelAgent = nil; router.policy.simpleOnly = false; return false }
        let first = settings.primary.makeProvider()
        let second = settings.secondary?.makeProvider()
        let provider: any ModelProvider
        switch (first, second) {
        case (let a?, let b?): provider = FallbackProvider(primary: a, secondary: b)
        case (let a?, nil): provider = a
        case (nil, let b?): provider = b      // only the second has a key: it works alone
        case (nil, nil): modelAgent = nil; router.policy.simpleOnly = false; return false
        }
        useModel(provider: provider, speed: settings.speed, observesAfterActions: true)
        return true
    }

    /// Plugs any provider in (tests use the stub). `observesAfterActions`: the agent reads the window after acting
    /// (the app's own model always does; a test turns it on only with a fake window).
    public func useModel(provider: any ModelProvider, speed: ModelSpeed = .stored, observesAfterActions: Bool = false) {
        guard let library else { return }
        let agent = ModelAgent(provider: provider, engine: engine, catalog: catalog, library: library, speed: speed)
        agent.observesAfterActions = observesAfterActions
        modelAgent = agent
        router.policy.simpleOnly = true     // a model is there for anything that is not a plain command
        Task { [weak agent] in
            await self.engine.setModeHandler { [weak agent] newSpeed in agent?.speed = newSpeed }
        }
    }

    public func setEvents(_ sink: (any AgentEventSink)?) async {
        eventSink = sink
        await engine.configure(events: .some(sink))
    }

    public var hasModel: Bool { modelAgent != nil }
    public var availableRoutines: [UserRoutine] { voiceRoutines?.available ?? [] }

    /// On the hotkey: connection and prompt cache get ready while the user is still speaking.
    public func warmUp() { if let a = modelAgent { Task.detached { await a.warmUp() } } }

    /// Instant stop: the engine stops starting steps and the model request is dropped.
    public func stop() async {
        engine.conversation.resetFollowUp()
        voiceRoutines?.clearRecent()
        broker.cancel()                 // a question that is open is answered «нет»
        modelAgent?.cancel()
        await engine.stop()
    }

    /// Dry run: the plan is shown and nothing is done.
    public func setDryRun(_ on: Bool, persist: Bool = true) async {
        var o = await engine.runOptions
        o.dryRun = on
        await engine.setOptions(o)
        if persist { UserDefaults.standard.set(on, forKey: "skydrive.dryRun") }
    }

    public func isDryRun() async -> Bool { await engine.runOptions.dryRun }

    // MARK: running a command

    public struct VoiceTiming: Sendable {
        public var vadPauseMs: Double
        public var asrMs: Double
        public var interimCount: Int
        // Only live capture has physical clock anchors; replay can supply durations alone.
        var capture: LiveVoiceMarks?
        public init(vadPauseMs: Double, asrMs: Double, interimCount: Int = 0) {
            self.vadPauseMs = vadPauseMs
            self.asrMs = asrMs
            self.interimCount = interimCount
            self.capture = nil
        }
    }

    /// Router first: a confident library or reflex match runs as a script, with no model call. Anything else goes to the model.
    /// `speculation`: what the voice loop already did while the phrase was being spoken; it is reconciled here.
    public func run(command: String, voice: VoiceTiming? = nil, speculation: SpeculationReport? = nil) async -> ExecutionOutcome {
        let outcome = await runCommand(SpeechTextProcessor.withoutAddress(command), voice: voice, speculation: speculation)
        voiceRoutines?.observe(outcome)
        return outcome
    }

    private func runCommand(_ command: String, voice: VoiceTiming?, speculation: SpeculationReport?) async -> ExecutionOutcome {
        let session: TraceSession
        if let v = voice, let capture = v.capture {
            session = TraceSession(voiceInputText: command, capture: capture, interimCount: v.interimCount)
        } else if let v = voice { session = TraceSession(voiceInputText: command, vadPauseMs: v.vadPauseMs, asrMs: v.asrMs, interimCount: v.interimCount) }
        else { session = TraceSession(inputText: command) }
        let spec = speculation ?? SpeculationReport(records: [])
        spec.mark(on: session)

        if voice != nil, YesNo.ignoreVoice(command, awaitingAnswer: false) {
            await undoLaunches(spec, keeping: { _ in false }, session: session)
            return await engine.finishAborted(session: session)
        }
        lastRunWasVoice = voice != nil
        if SpeechTextProcessor.isAddressOnly(command) {
            await undoLaunches(spec, keeping: { _ in false }, session: session)
            let plan = EverydaySpeech.say(command, "Слушаю")
            session.setRoute(name: plan.routeName, handTier: plan.primaryTier)
            session.mark(.planSelected, detail: plan.routeName)
            return await engine.execute(plan: plan, session: session)
        }
        // «отмени», «верни как было» on their own: the last reversible command comes back the way it was.
        // Only when there is one: otherwise the phrase keeps its old meaning (a withdrawn phrase, ⌘Z in the front app).
        if wantsUndo(command) {
            await undoLaunches(spec, keeping: { _ in false }, session: session)
            if let outcome = await engine.undoLast() { return outcome }
        }
        // «…нет, отмена»: the speaker took the command back. It stays local: no memory, no model, nothing runs.
        if case .aborted = SpeechTextProcessor.resolveSelfCorrection(command.trimmingCharacters(in: .whitespacesAndNewlines)) {
            await undoLaunches(spec, keeping: { _ in false }, session: session)
            engine.conversation.resetFollowUp()
            return await engine.finishAborted(session: session)
        }
        if let request = SceneRequest.parse(command) {
            await undoLaunches(spec, keeping: { _ in false }, session: session)
            let agent = modelAgent
            let epoch = await engine.stopEpoch
            let plan = request.plan(command, hasModel: agent != nil)
            session.setRoute(name: plan.routeName, handTier: plan.primaryTier)
            session.mark(.planSelected, detail: plan.routeName)
            let read = await engine.execute(plan: plan, session: session)
            // Reading and comparing are local even after a failure. Only an explicit
            // request to explain/translate the current view can start a model call.
            guard request.explain, request.target == .current || request.target == .pointer,
                  let agent, agent === modelAgent, read.trace.status == .succeeded,
                  let text = read.stepResults.last?.detail, !text.isEmpty, !Task.isCancelled,
                  await engine.stopEpoch == epoch, !(await engine.runOptions.dryRun) else { return read }
            let excerpt = SceneRequest.modelExcerpt(text, question: command)
            guard !excerpt.isEmpty else { return read }
            return await agent.run(text: command, snapshot: excerpt, events: eventSink, screenQuestion: true)
        }
        // Short elliptical follow-ups («А завтра?», «А в Алматы?», «А свободное время?», «Не, я про другое»):
        // resolve deterministically against the active conversation topic, or hand off cleanly to the model.
        let last = engine.conversation.latestTurn()
        if EverydaySpeech.explanationOnly(command), let agent = modelAgent {
            await undoLaunches(spec, keeping: { _ in false }, session: session)
            return await agent.run(text: command, session: session, events: eventSink)
        }
        if let decision = voiceRoutines?.resolve(command, last: last) {
            switch decision {
            case .teach(let proposal):
                await undoLaunches(spec, keeping: { _ in false }, session: session)
                return await engine.teach(proposal, session: session)
            case .run(let plan):
                session.setRoute(name: plan.routeName, handTier: plan.primaryTier)
                session.mark(.planSelected, detail: plan.routeName)
                // A compound command can grow out of a correctly predicted app launch.
                // Retain only targets that are actually part of the complete command.
                await reconcile(spec, with: plan, session: session)
                return await engine.execute(plan: plan, session: session, reusing: reusableReads(spec, for: plan))
            }
        }
        let followUp = FollowUpResolver.resolve(
            command,
            topic: last?.topic,
            tables: library?.tables ?? .empty,
            hasModel: modelAgent != nil, last: last
        )
        if case .plan(let plan) = followUp {
            session.setRoute(name: plan.routeName, handTier: plan.primaryTier)
            session.mark(.planSelected, detail: "\(plan.routeName) (conf=1.00, steps=\(plan.steps.count))")
            await reconcile(spec, with: plan, session: session)
            return await engine.execute(plan: plan, session: session, reusing: reusableReads(spec, for: plan))
        }
        let deferFollowUp: Bool
        if case .deferToModel = followUp { deferFollowUp = true } else { deferFollowUp = false }
        // «найди мне какой-нибудь видос»: the choice is left to the agent, so a template must not paste the words into a search box.
        let judgement = modelAgent != nil && (deferFollowUp || JudgementGate.needsJudgement(command))
        if let plan = (judgement ? router.localDialoguePlan(command) : routeOnce(command)),
           !(modelAgent != nil && Self.modelShouldTake(command, plan: plan)) {
            session.setRoute(name: plan.routeName, handTier: plan.primaryTier)
            session.mark(.planSelected, detail: "\(plan.routeName) (conf=\(String(format: "%.2f", plan.confidence)), steps=\(plan.steps.count))")
            await reconcile(spec, with: plan, session: session)
            let outcome = await engine.execute(plan: plan, session: session, reusing: reusableReads(spec, for: plan))
            // The library guessed wrong («нажми отменить» looked for a menu item, there was a button): the model looks at the
            // screen and does it. Not after «нет» or «стоп».
            guard outcome.trace.status == .failed, let agent = modelAgent, !(await engine.runOptions.dryRun) else { return outcome }
            // Never repeat a write when Calendar/Reminders may already have accepted it.
            if plan.steps.contains(where: { if case .op(let op) = $0.action { return ["reminders.add", "calendar.new_event", "notes.new", "msg.send"].contains(op.name) }; return false }) { return outcome }
            let why = outcome.trace.errorMessage ?? "не получилось"
            let retry = TraceSession(inputText: command)
            retry.mark(.planSelected, detail: "model after library failed: \(plan.routeName)")
            return await agent.run(text: command, snapshot: agent.screenSnapshotIfRelevant(for: command, axHand: axHand),
                                   alreadyDone: "Команда «\(plan.routeName)» уже пробовалась и не сработала: \(why). Сделай по-другому, глядя на экран.",
                                   untrusted: [], session: retry, events: eventSink)
        }
        // A plan the model made earlier for this very phrase and that worked: no model call.
        // Not for a request left to judgement: «что-нибудь посмотреть» should not replay yesterday's pick.
        if !judgement, let memory, let plan = await memory.recall(command, catalog: catalog) {
            session.setRoute(name: "memory", handTier: plan.primaryTier)
            session.mark(.planSelected, detail: "memory (steps=\(plan.steps.count))")
            await reconcile(spec, with: plan, session: session)
            let outcome = await engine.execute(plan: plan, session: session, reusing: reusableReads(spec, for: plan))
            if outcome.trace.status == .failed { await memory.forget(command) }
            return outcome
        }
        guard let agent = modelAgent else {
            // Already routed above. Keep the original trace (including the cost of the miss).
            await undoLaunches(spec, keeping: { _ in false }, session: session)
            engine.conversation.resetFollowUp()
            return await engine.finishUnmatched(text: command, session: session)
        }
        // The final phrase decides which early steps still stand: the planner reads it the same way it read the interims.
        let finalKeys: Set<String>
        if spec.records.isEmpty { finalKeys = [] } else if case .steps(let kinds) = SpeculativePlanner.intent(
            text: command, plan: nil, router: router, risk: engine.riskPolicy, axTrusted: axHand.isTrusted()) {
            finalKeys = Set(kinds.map(\.key))
        } else { finalKeys = [] }
        // Still standing: what the final phrase itself asks for, and the reads of the plan version current at the end
        // of speech (data the model would otherwise spend a turn on). Steps of voided versions are left out.
        let valid = spec.records.filter { r in
            r.ok && (finalKeys.contains(r.kind.key) || (r.kind.isReadOnly && r.revision == spec.finalRevision))
        }
        let snapshot: String?
        if let early = SpeculationReport.latestRead(in: valid), let s = await engine.adoptSpeculativeRead(early) {
            // Read while the user was still speaking and still the same window: it becomes the live snapshot the
            // model's @refs point into, and the window is not read a second time.
            session.mark(.speculativeReused, detail: "ax.window rev=\(early.revision) for the model")
            snapshot = s.formattedText
        } else {
            snapshot = agent.screenSnapshotIfRelevant(for: command, axHand: axHand)
        }
        // An early launch the final phrase no longer asks for (a corrected target) is taken back before the model starts.
        await undoLaunches(spec, keeping: { finalKeys.contains(SpeculativeKind.openApp($0).key) }, session: session)
        let note = spec.records.isEmpty ? nil : spec.modelNote(valid: valid, frontApp: NSWorkspace.shared.frontmostApplication?.localizedName)
        // Tab titles read early go to the model as data: third-party text, so the firewall is on from the start.
        let readTabs = valid.contains { if case .listTabs = $0.kind { return true } else { return false } }
        let outcome = await agent.run(text: command, snapshot: snapshot, alreadyDone: note, untrusted: readTabs ? ["страницу браузера"] : [],
                                      session: session, events: eventSink)
        if !judgement, let memory, !(await engine.runOptions.dryRun) { await memory.remember(command, plan: outcome.plan, outcome: outcome) }
        return outcome
    }

    /// A long or loosely matched phrase goes to the model even when a library command fits: «в чат gpt открой новый чат»
    /// is not «новое сообщение». Short exact commands («громче», «закрой вкладку») stay instant.
    static func modelShouldTake(_ command: String, plan: ExecutionPlan) -> Bool {
        if plan.routeName.hasPrefix("dialogue.") { return false }
        let words = RuMorph.tokenize(command).count
        if plan.confidence < 0.9 { return true }
        return words >= 7 && plan.confidence < 0.97
    }

    // MARK: privacy

    /// «Очистить всю историю и логи»: the command history and remembered plans, traces.jsonl, steps.jsonl,
    /// the conversation the model sees, and the undo stack. The app list and settings stay.
    public func clearAllHistory() async {
        await traceRecorder.clearAll()
        try? await store?.clearHistory()
        await stepLog?.clear()
        engine.conversation.clear()
        voiceRoutines?.clearRecent()
        engine.undo.clear()
        ClosedTabStack.shared.clear()
    }

    // MARK: undo

    /// The last reversible command, as the «↩ Отменить» button shows it; nil when there is nothing to take back.
    public var undoTitle: String? { engine.undo.latest?.title }

    /// The phrase asks to take back the last command, and there is one to take back.
    var awaitingRoutineSteps: Bool {
        engine.conversation.latestTurn(maxAge: 90)?.operation?["pendingRoutine"] != nil
    }

    public func wantsUndo(_ command: String) -> Bool {
        guard UndoIntent.matches(command), engine.undo.canUndo else { return false }
        let pending = engine.conversation.latestTurn(maxAge: 90)?.operation
        return pending?["pendingTitle"] == nil && pending?["pendingSubject"] == nil && pending?["pendingRoutine"] == nil
    }

    /// «↩ Отменить», ⌘Z in the island, «отмени», «верни как было»: the last reversible command comes back.
    /// nil: nothing to take back. An open question is not touched here: there «отмени» is «нет» (see the broker).
    @discardableResult
    public func undo() async -> ExecutionOutcome? {
        modelAgent?.cancel()
        return await engine.undoLast()
    }

    // MARK: speculation reconciliation

    /// Compares what ran early with the final plan: launches the plan does not use are hidden, launches it uses are
    /// marked as done ahead (the plan's own step only brings the app forward). Early window reads never touched the
    /// live ref table, so a ref click is unaffected; a click by name gets the early read only if the window is the same.
    private func reconcile(_ spec: SpeculationReport, with plan: ExecutionPlan, session: TraceSession) async {
        guard !spec.records.isEmpty else { return }
        for r in spec.records where r.ok {
            if case .openApp(let app) = r.kind, SpeculationReport.plan(plan, needs: app) {
                session.mark(.speculativeReused, detail: "\(r.kind.key) rev=\(r.revision): \(r.launchedApp ? "launched during speech" : "was running"), the plan activates it")
            }
        }
        let clicksByName = plan.steps.contains { st in
            if case .clickElementByName = st.action { return true }
            if case .op(let c) = st.action { return c.name == "ax.click_name" }
            return false
        }
        if clicksByName, let read = SpeculationReport.latestRead(in: currentReads(spec)), await engine.adoptSpeculativeRead(read) != nil {
            session.mark(.speculativeReused, detail: "\(read.kind.key) rev=\(read.revision): the click uses this window read")
        }
        await undoLaunches(spec, keeping: { SpeculationReport.plan(plan, needs: $0) }, session: session)
    }

    /// Reads of the plan version that was current when the speech ended; reads of voided versions are never used.
    private func currentReads(_ spec: SpeculationReport) -> [SpeculativeRecord] {
        spec.records.filter { $0.ok && $0.kind.readsWindow && $0.revision == spec.finalRevision }
    }

    /// Window reads the final plan can take as they are (adopted at the step, if the window is still the same).
    private func reusableReads(_ spec: SpeculationReport, for plan: ExecutionPlan) -> [SpeculativeRecord] {
        guard plan.steps.contains(where: { ExecutionEngine.reuseKey($0.action) != nil }),
              let r = SpeculationReport.latestRead(in: currentReads(spec)) else { return [] }
        return [r]
    }

    private func undoLaunches(_ spec: SpeculationReport, keeping: (AppEntry) -> Bool, session: TraceSession?) async {
        for rec in spec.launches {
            guard case .openApp(let app) = rec.kind, !keeping(app) else { continue }
            await engine.undoSpeculativeLaunch(rec, session: session)
        }
    }

    /// A phrase that never reached a command (stopped, withdrawn, silence, an answer to a question): every early
    /// launch is taken back.
    public func discardSpeculation(_ spec: SpeculationReport) async {
        await undoLaunches(spec, keeping: { _ in false }, session: nil)
    }
}

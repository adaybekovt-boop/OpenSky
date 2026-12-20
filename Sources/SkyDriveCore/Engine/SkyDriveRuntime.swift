import Foundation

/// High-level runtime facade tying Setup, Store, Router, Hands, Engine, and Trace together.
public final class SkyDriveRuntime: @unchecked Sendable {
    public let catalog: AppCatalog
    public let router: CommandRouter
    public let engine: ExecutionEngine
    public let traceRecorder: TraceRecorder
    public let store: SQLiteStore?
    public let axHand: AccessibilityHand
    public let scriptHand: ScriptHand
    public let library: CommandLibrary?
    /// Where «да» comes from: voice, Enter, the card's button.
    public let broker = ConfirmationBroker()
    public let memory: PlanMemory?
    public let stepLog: StepLog?
    /// The latest command was spoken: the app turns the microphone on for the answer to a question.
    public private(set) var lastRunWasVoice = false
    public private(set) var modelAgent: ModelAgent?
    private var eventSink: (any AgentEventSink)?

    public init(
        catalog: AppCatalog,
        store: SQLiteStore?,
        traceRecorder: TraceRecorder,
        snapshotEngine: any WindowSnapshotEngine = SwiftAXSnapshotEngine(),
        library: CommandLibrary? = CommandLibrary.load(knownOps: OpRegistry.allKnownOps),
        stepLogURL: URL? = nil,
        registry: OpRegistry = .standard
    ) {
        self.memory = store.map { PlanMemory(store: $0) }
        self.stepLog = stepLogURL.map { StepLog(url: $0) }
        self.catalog = catalog
        self.store = store
        self.traceRecorder = traceRecorder
        self.library = library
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
            catalog = AppCatalog(entries: cached)
        } else {
            catalog = scanner.scan(progress: scanProgress)
            if let store {
                try? await store.saveApps(catalog.entries)
            }
        }

        let recorder = TraceRecorder(logFileURL: traceLogURL)
        let runtime = SkyDriveRuntime(catalog: catalog, store: store, traceRecorder: recorder,
                                      library: .load(includeUser: includeUserCommands, knownOps: OpRegistry.allKnownOps),
                                      stepLogURL: stepLogURL)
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

    // MARK: model

    /// Builds the model path from the saved settings and the Keychain; returns false when there is no key to use.
    @discardableResult
    public func configureModel(settings: ModelSettings = .load()) -> Bool {
        guard settings.providerEnabled, library != nil else { modelAgent?.cancel(); modelAgent = nil; router.policy.simpleOnly = false; return false }
        let key = settings.apiKey()
        if key == nil && !settings.keyIsOptional { modelAgent = nil; router.policy.simpleOnly = false; return false }
        let provider: any ModelProvider
        switch settings.kind {
        case .anthropic:
            provider = AnthropicProvider(apiKey: key ?? "", model: settings.model, baseURL: settings.baseURL)
        case .openAICompatible:
            provider = OpenAICompatibleProvider(apiKey: key, model: settings.model, baseURL: settings.baseURL)
        }
        useModel(provider: provider, speed: settings.speed)
        return true
    }

    /// Plugs any provider in (tests use the stub).
    public func useModel(provider: any ModelProvider, speed: ModelSpeed = .stored) {
        guard let library else { return }
        let agent = ModelAgent(provider: provider, engine: engine, catalog: catalog, library: library, speed: speed)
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

    /// On the hotkey: connection and prompt cache get ready while the user is still speaking.
    public func warmUp() { if let a = modelAgent { Task.detached { await a.warmUp() } } }

    /// Instant stop: the engine stops starting steps and the model request is dropped.
    public func stop() async {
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
    public func run(command: String, voice: VoiceTiming? = nil) async -> ExecutionOutcome {
        let session: TraceSession
        if let v = voice, let capture = v.capture {
            session = TraceSession(voiceInputText: command, capture: capture, interimCount: v.interimCount)
        } else if let v = voice { session = TraceSession(voiceInputText: command, vadPauseMs: v.vadPauseMs, asrMs: v.asrMs, interimCount: v.interimCount) }
        else { session = TraceSession(inputText: command) }

        lastRunWasVoice = voice != nil
        // «…нет, отмена»: the speaker took the command back. It stays local: no memory, no model, nothing runs.
        if case .aborted = SpeechTextProcessor.resolveSelfCorrection(command.trimmingCharacters(in: .whitespacesAndNewlines)) {
            return await engine.finishAborted(session: session)
        }
        // «найди мне какой-нибудь видос»: the choice is left to the agent, so a template must not paste the words into a search box.
        let judgement = modelAgent != nil && JudgementGate.needsJudgement(command)
        if let plan = (judgement ? router.localDialoguePlan(command) : router.route(command)) {
            session.setRoute(name: plan.routeName, handTier: plan.primaryTier)
            session.mark(.planSelected, detail: "\(plan.routeName) (conf=\(String(format: "%.2f", plan.confidence)), steps=\(plan.steps.count))")
            return await engine.execute(plan: plan, session: session)
        }
        // A plan the model made earlier for this very phrase and that worked: no model call.
        // Not for a request left to judgement: «что-нибудь посмотреть» should not replay yesterday's pick.
        if !judgement, let memory, let plan = await memory.recall(command, catalog: catalog) {
            session.setRoute(name: "memory", handTier: plan.primaryTier)
            session.mark(.planSelected, detail: "memory (steps=\(plan.steps.count))")
            let outcome = await engine.execute(plan: plan, session: session)
            if outcome.trace.status == .failed { await memory.forget(command) }
            return outcome
        }
        guard let agent = modelAgent else {
            // Already routed above. Keep the original trace (including the cost of the miss).
            return await engine.finishUnmatched(text: command, session: session)
        }
        let snapshot = agent.screenSnapshotIfRelevant(for: command, axHand: axHand)
        let outcome = await agent.run(text: command, snapshot: snapshot, session: session, events: eventSink)
        if !judgement, let memory, !(await engine.runOptions.dryRun) { await memory.remember(command, plan: outcome.plan, outcome: outcome) }
        return outcome
    }
}

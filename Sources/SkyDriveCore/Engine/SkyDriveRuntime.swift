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
    public private(set) var modelAgent: ModelAgent?
    private var eventSink: (any AgentEventSink)?

    public init(
        catalog: AppCatalog,
        store: SQLiteStore?,
        traceRecorder: TraceRecorder,
        snapshotEngine: any WindowSnapshotEngine = SwiftAXSnapshotEngine(),
        library: CommandLibrary? = CommandLibrary.load(knownOps: OpRegistry.allKnownOps)
    ) {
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
            tables: library?.tables ?? .empty
        )
    }

    public static func bootstrap(
        databasePath: String = SQLiteStore.defaultDatabasePath(),
        traceLogURL: URL? = TraceRecorder.defaultLogURL(),
        rescanApps: Bool = true
    ) async -> SkyDriveRuntime {
        let store = try? SQLiteStore(path: databasePath)
        let scanner = AppScanner()
        let catalog: AppCatalog

        if !rescanApps, let store, let cached = try? await store.loadApps(), !cached.isEmpty {
            catalog = AppCatalog(entries: cached)
        } else {
            catalog = scanner.scan()
            if let store {
                try? await store.saveApps(catalog.entries)
            }
        }

        let recorder = TraceRecorder(logFileURL: traceLogURL)
        let runtime = SkyDriveRuntime(catalog: catalog, store: store, traceRecorder: recorder)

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
        guard let library else { modelAgent = nil; return false }
        let key = settings.apiKey()
        if key == nil && !settings.keyIsOptional { modelAgent = nil; return false }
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
        modelAgent = ModelAgent(provider: provider, engine: engine, catalog: catalog, library: library, speed: speed)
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
        modelAgent?.cancel()
        await engine.stop()
    }

    // MARK: running a command

    public struct VoiceTiming: Sendable {
        public var vadPauseMs: Double
        public var asrMs: Double
        public var interimCount: Int
        public init(vadPauseMs: Double, asrMs: Double, interimCount: Int = 0) {
            self.vadPauseMs = vadPauseMs
            self.asrMs = asrMs
            self.interimCount = interimCount
        }
    }

    /// Router first: a confident library or reflex match runs as a script, with no model call. Anything else goes to the model.
    public func run(command: String, voice: VoiceTiming? = nil) async -> ExecutionOutcome {
        let session: TraceSession
        if let v = voice { session = TraceSession(voiceInputText: command, vadPauseMs: v.vadPauseMs, asrMs: v.asrMs, interimCount: v.interimCount) }
        else { session = TraceSession(inputText: command) }

        if let plan = router.route(command) {
            session.setRoute(name: plan.routeName, handTier: plan.primaryTier)
            session.mark(.planSelected, detail: "\(plan.routeName) (conf=\(String(format: "%.2f", plan.confidence)), steps=\(plan.steps.count))")
            return await engine.execute(plan: plan, session: session)
        }
        guard let agent = modelAgent else {
            if let v = voice {
                return await engine.executeVoice(text: command, vadPauseMs: v.vadPauseMs, asrMs: v.asrMs, interimCount: v.interimCount, using: router)
            }
            return await engine.execute(text: command, using: router)
        }
        let snapshot = agent.screenSnapshotIfRelevant(for: command, axHand: axHand)
        return await agent.run(text: command, snapshot: snapshot, session: session, events: eventSink)
    }
}

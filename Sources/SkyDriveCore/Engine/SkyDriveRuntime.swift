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

    public init(
        catalog: AppCatalog,
        store: SQLiteStore?,
        traceRecorder: TraceRecorder,
        snapshotEngine: any WindowSnapshotEngine = SwiftAXSnapshotEngine()
    ) {
        self.catalog = catalog
        self.store = store
        self.traceRecorder = traceRecorder
        self.router = CommandRouter(catalog: catalog)
        self.axHand = AccessibilityHand(snapshotEngine: snapshotEngine)
        self.scriptHand = ScriptHand()
        self.engine = ExecutionEngine(
            urlHand: URLWorkspaceHand(),
            scriptHand: scriptHand,
            axHand: axHand,
            riskPolicy: RiskPolicy(),
            traceRecorder: traceRecorder,
            store: store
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

    public func run(command: String) async -> ExecutionOutcome {
        await engine.execute(text: command, using: router)
    }
}

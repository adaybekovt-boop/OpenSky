import AppKit
import Combine
import Foundation
import SkyDriveCore

public enum AgentUIState: Equatable {
    case ready
    case running
    case error
}

public enum PanelTab: String, CaseIterable, Identifiable {
    case trace = "Trace"
    case snapshot = "Снимок окна (AX)"
    case apps = "Приложения"

    public var id: String { rawValue }
}

@MainActor
public final class SkyDriveViewModel: ObservableObject {
    @Published public var inputText: String = ""
    @Published public var selectedTab: PanelTab = .trace
    @Published public var uiState: AgentUIState = .ready
    @Published public var statusMessage: String = "Готов (⌥Space — открыть, Enter — выполнить)"
    @Published public var traces: [CommandTrace] = []
    @Published public var selectedTraceID: UUID?
    @Published public var latestSnapshot: WindowSnapshot?
    @Published public var apps: [AppEntry] = []
    @Published public var isAccessibilityTrusted: Bool = false
    @Published public var traceLogPath: String = ""
    @Published public var appSearchFilter: String = ""

    public private(set) var runtime: SkyDriveRuntime?
    private var currentRunTask: Task<Void, Never>?
    private var previousFrontApp: NSRunningApplication?

    public var onStateChanged: ((AgentUIState) -> Void)?

    public init() {}

    public func bootstrap() async {
        let rt = await SkyDriveRuntime.bootstrap(rescanApps: true)
        self.runtime = rt
        self.apps = rt.catalog.entries
        self.isAccessibilityTrusted = rt.axHand.isTrusted()
        self.traceLogPath = await rt.traceRecorder.logPath() ?? ""
        self.statusMessage = "Словарь: \(apps.count) приложений · Готов"
    }

    public func refreshPermissions() {
        isAccessibilityTrusted = runtime?.axHand.isTrusted() ?? SwiftAXSnapshotEngine().isAccessibilityTrusted()
    }

    public func capturePreviousFrontApp() {
        if let front = NSWorkspace.shared.frontmostApplication,
           front.processIdentifier != getpid() {
            previousFrontApp = front
        }
    }

    public func requestAccessibilityPermission() {
        _ = SwiftAXSnapshotEngine.requestAccessibilityPrompt()
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
            NSWorkspace.shared.open(url)
        }
        refreshPermissions()
    }

    public func rescanApplications() {
        Task {
            await bootstrap()
        }
    }

    public func executeCurrentInput() {
        let command = inputText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !command.isEmpty else { return }
        execute(command: command)
    }

    public func execute(command: String) {
        guard let runtime else { return }
        currentRunTask?.cancel()
        setState(.running)
        statusMessage = "Выполняю: «\(command)»…"

        currentRunTask = Task { [weak self] in
            guard let self else { return }
            let outcome = await runtime.run(command: command)
            self.traces.insert(outcome.trace, at: 0)
            if self.traces.count > 200 {
                self.traces.removeLast(self.traces.count - 200)
            }
            self.selectedTraceID = outcome.trace.id
            if let snap = outcome.snapshot {
                self.latestSnapshot = snap
            }

            switch outcome.trace.status {
            case .succeeded:
                let t1 = outcome.trace.textToFirstActionMs.map { String(format: "%.1f", $0) } ?? "-"
                let t2 = outcome.trace.textToVisibleResultMs.map { String(format: "%.1f", $0) } ?? "-"
                self.statusMessage = "\(outcome.trace.outputSummary ?? "Готово")  (action \(t1) мс · visible \(t2) мс)"
                self.setState(.ready)
            case .requiresConfirmation:
                self.statusMessage = "Требуется «да»: \(outcome.trace.outputSummary ?? "")"
                self.setState(.ready)
            case .cancelled:
                self.statusMessage = "Остановлено пользователем"
                self.setState(.ready)
            case .failed, .running:
                self.statusMessage = outcome.trace.errorMessage ?? "Ошибка выполнения"
                self.setState(.error)
            }
            self.refreshPermissions()
        }
    }

    public func captureSnapshotOfPreviousApp() {
        guard let runtime else { return }
        refreshPermissions()
        setState(.running)

        Task { [weak self] in
            guard let self else { return }
            let session = TraceSession(inputText: "снимок окна")
            session.setRoute(name: "ax.snapshot", handTier: 3)
            session.mark(.planSelected, detail: "ax.snapshot")

            do {
                let targetApp = self.previousFrontApp ?? NSWorkspace.shared.frontmostApplication
                guard let app = targetApp else {
                    throw HandError.noActiveWindow
                }
                let pid = app.processIdentifier
                let appName = app.localizedName ?? app.bundleIdentifier ?? "App"
                let bundleID = app.bundleIdentifier
                let axHand = runtime.axHand
                let result = try await Task.detached(priority: .userInitiated) {
                    try axHand.captureApplication(
                        pid: pid,
                        appName: appName,
                        bundleID: bundleID,
                        maxElements: 300
                    ) {
                        session.mark(.firstAction, detail: "tier=3 AX capture \(appName)")
                    }
                }.value
                if let snap = result.snapshot {
                    session.mark(
                        .snapshotCollected,
                        detail: "elements=\(snap.elements.count) visited=\(snap.visitedNodeCount) duration=\(String(format: "%.2f", snap.durationMs))ms"
                    )
                    self.latestSnapshot = snap
                }
                session.mark(.visibleResult, detail: result.summary)
                let finished = session.finish(status: .succeeded, summary: result.summary)
                await runtime.traceRecorder.record(finished)
                self.traces.insert(finished, at: 0)
                self.selectedTraceID = finished.id
                self.statusMessage = result.summary
                self.setState(.ready)
            } catch {
                let finished = session.finish(status: .failed, error: error.localizedDescription)
                await runtime.traceRecorder.record(finished)
                self.traces.insert(finished, at: 0)
                self.selectedTraceID = finished.id
                self.statusMessage = error.localizedDescription
                self.setState(.error)
            }
        }
    }

    public func clickSnapshotRef(_ ref: Int) {
        execute(command: "нажми @\(ref)")
    }

    public func stopExecution() {
        currentRunTask?.cancel()
        currentRunTask = nil
        if let runtime {
            Task { await runtime.engine.stop() }
        }
        statusMessage = "Остановлено"
        setState(.ready)
    }

    public var selectedTrace: CommandTrace? {
        if let id = selectedTraceID, let found = traces.first(where: { $0.id == id }) {
            return found
        }
        return traces.first
    }

    public var filteredApps: [AppEntry] {
        let q = appSearchFilter.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !q.isEmpty else { return apps }
        return apps.filter { app in
            app.englishName.lowercased().contains(q)
                || app.localizedName.lowercased().contains(q)
                || app.bundleID.lowercased().contains(q)
                || app.aliases.contains(where: { $0.lowercased().contains(q) })
        }
    }

    private func setState(_ newState: AgentUIState) {
        uiState = newState
        onStateChanged?(newState)
    }
}

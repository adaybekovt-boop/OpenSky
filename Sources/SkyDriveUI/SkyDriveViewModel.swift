import AppKit
import Combine
import Foundation
import SkyDriveCore

public enum AgentUIState: Equatable {
    case ready
    case listening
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
    @Published public var statusMessage: String = "Готов (⌥Space — голос/ввод, Enter — выполнить)"
    @Published public var voiceStatus: String = "Голос: инициализация…"
    @Published public var interimTranscript: String = ""
    @Published public var interimRoutePreview: String = ""
    @Published public var isVoiceReady: Bool = false
    @Published public var isListening: Bool = false
    @Published public var isMicAuthorized: Bool = false
    @Published public var traces: [CommandTrace] = []
    @Published public var selectedTraceID: UUID?
    @Published public var latestSnapshot: WindowSnapshot?
    @Published public var apps: [AppEntry] = []
    @Published public var isAccessibilityTrusted: Bool = false
    @Published public var traceLogPath: String = ""
    @Published public var appSearchFilter: String = ""
    /// What the agent is doing now (from the overlay): the oval under the notch and the menu bar icon follow it.
    @Published public var agentPhase: AgentPhase = .idle
    /// Progress of the application scan (first launch shows it).
    @Published public var scanDone = 0
    @Published public var scanTotal = 0

    public private(set) var runtime: SkyDriveRuntime?
    public private(set) var voiceController: VoiceSessionController?
    private var currentRunTask: Task<Void, Never>?
    private var previousFrontApp: NSRunningApplication?

    public var onStateChanged: ((AgentUIState) -> Void)?
    /// The runtime exists (apps scanned, store open); voice is still loading after this.
    public var onRuntimeReady: (@MainActor (SkyDriveRuntime) -> Void)?

    public init() {}

    public func bootstrap() async {
        let rt = await SkyDriveRuntime.bootstrap(rescanApps: true, scanProgress: { [weak self] done, total in
            // Not every app: the main thread gets a few dozen updates, not thousands.
            guard done == total || done % 8 == 0 else { return }
            DispatchQueue.main.async { MainActor.assumeIsolated { self?.scanDone = done; self?.scanTotal = total } }
        })
        self.runtime = rt
        rt.configureModel()                 // the model path exists only when a key (or a local server) is set
        onRuntimeReady?(rt)
        self.apps = rt.catalog.entries
        self.isAccessibilityTrusted = rt.axHand.isTrusted()
        self.isMicAuthorized = WarmMicrophone.authorizationStatus() == .authorized
        self.traceLogPath = await rt.traceRecorder.logPath() ?? ""
        self.statusMessage = "Словарь: \(apps.count) приложений · Готов"

        let vc = VoiceSessionController(runtime: rt)
        self.voiceController = vc
        await vc.setCallbacks(
            onInterim: { [weak self] update in
                Task { @MainActor [weak self] in
                    self?.interimTranscript = update.normalizedText
                    self?.interimRoutePreview = update.routeName ?? (update.isIncomplete ? "слушаю продолжение…" : "—")
                }
            },
            onFinal: { [weak self] outcome in
                Task { @MainActor [weak self] in
                    self?.handleVoiceOutcome(outcome)
                }
            },
            onStatus: { [weak self] msg in
                Task { @MainActor [weak self] in
                    self?.voiceStatus = msg
                }
            }
        )

        Task {
            do {
                let stats = try await vc.prepareAll(warmMic: self.isMicAuthorized)
                self.isVoiceReady = true
                self.voiceStatus = String(
                    format: "Голос готов (VAD %.0f мс · Parakeet v3 %.0f мс · тёплый микрофон %.0f мс)",
                    stats.vadLoadMs, stats.asrLoadMs, stats.micWarmMs
                )
            } catch {
                self.voiceStatus = "Голос недоступен: \(error.localizedDescription)"
            }
        }
    }

    public func toggleVoiceListening() {
        guard let voiceController else { return }
        if isListening {
            Task {
                await voiceController.stopListening()
                self.isListening = false
                self.setState(.ready)
                self.voiceStatus = "Запись остановлена (микрофон тёплый)"
            }
            return
        }

        Task {
            let granted = await WarmMicrophone.requestPermission()
            self.isMicAuthorized = granted
            guard granted else {
                self.voiceStatus = MicrophoneError.permissionDenied.localizedDescription
                self.setState(.error)
                return
            }
            do {
                if !self.isVoiceReady {
                    _ = try await voiceController.prepareAll(warmMic: true)
                    self.isVoiceReady = true
                }
                self.interimTranscript = ""
                self.interimRoutePreview = ""
                let toggleMs = try await voiceController.startListening()
                self.isListening = true
                self.setState(.listening)
                self.statusMessage = String(format: "Слушаю… (тёплый старт %.2f мс)", toggleMs)
            } catch {
                self.voiceStatus = "Ошибка голоса: \(error.localizedDescription)"
                self.setState(.error)
            }
        }
    }

    public func stopListeningIfActive() {
        guard let voiceController, isListening else { return }
        Task {
            await voiceController.stopListening()
            self.isListening = false
            self.setState(.ready)
        }
    }

    private func handleVoiceOutcome(_ outcome: VoiceCommandOutcome) {
        self.isListening = false
        self.inputText = outcome.finalTranscript
        self.interimTranscript = ""
        self.interimRoutePreview = ""

        if let exec = outcome.execution {
            self.traces.insert(exec.trace, at: 0)
            if self.traces.count > 200 {
                self.traces.removeLast(self.traces.count - 200)
            }
            self.selectedTraceID = exec.trace.id
            if let snap = exec.snapshot {
                self.latestSnapshot = snap
            }
            let total = exec.trace.speechToFirstActionMs.map { String(format: "%.0f", $0) } ?? "-"
            let vad = exec.trace.speechToVadEndMs.map { String(format: "%.0f", $0) } ?? "-"
            let asr = exec.trace.vadEndToTextReadyMs.map { String(format: "%.0f", $0) } ?? "-"
            let rest = exec.trace.textToFirstActionMs.map { String(format: "%.1f", $0) } ?? "-"
            self.statusMessage = "\(exec.trace.outputSummary ?? exec.trace.errorMessage ?? "")  [итого \(total) мс = VAD \(vad) + ASR \(asr) + ост \(rest)]"
            self.setState(exec.trace.status == .succeeded ? .ready : .error)
        } else {
            self.statusMessage = "Отменено самопоправкой: «\(outcome.rawTranscript)»"
            self.setState(.ready)
        }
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
        // A typed «да» / «нет» answers the open question; it is not a command.
        if runtime.broker.pending != nil, runtime.broker.handleSpoken(command) { inputText = ""; return }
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
        stopListeningIfActive()
        if let runtime {
            Task { await runtime.stop() }   // engine and model request together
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

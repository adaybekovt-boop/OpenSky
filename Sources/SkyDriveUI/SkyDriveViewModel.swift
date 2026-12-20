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
    private var startup: Task<Void, Never>?
    private var preparing: Task<Void, Never>?
    private var starting: Task<Void, Never>?
    private var stopping: Task<Void, Never>?
    @Published public private(set) var isStartingVoice = false
    /// Hands-free mode: on from the hotkey or the mic button until the user turns it off.
    @Published public private(set) var voiceSessionActive = false
    /// What the agent is doing right now, for the island: «Открываю Safari», step 2 of 4.
    @Published public var stepCaption: String?
    @Published public var stepIndex = 0
    @Published public var stepTotal = 0
    /// The model has not answered for a few seconds.
    @Published public var connectionSlow = false

    public func showStep(index: Int, total: Int, caption: String) {
        stepIndex = index; stepTotal = total; stepCaption = caption
    }
    public func clearStep() { stepCaption = nil; stepIndex = 0; stepTotal = 0; connectionSlow = false }
    private let makeRuntime: (@MainActor () async -> SkyDriveRuntime)?
    private var previousFrontApp: NSRunningApplication?

    public var onStateChanged: ((AgentUIState) -> Void)?
    /// The runtime exists (apps scanned, store open); voice is still loading after this.
    public var onRuntimeReady: (@MainActor (SkyDriveRuntime) async -> Void)?

    /// An injected runtime owns its configuration. Headless runs never touch Keychain or warm the microphone.
    public init(makeRuntime: (@MainActor () async -> SkyDriveRuntime)? = nil) {
        self.makeRuntime = makeRuntime
    }

    public func bootstrap() async {
        if let startup { await startup.value; return }
        guard runtime == nil else { return }
        let task = Task { await self.loadRuntime() }
        startup = task
        await task.value
        startup = nil
    }

    private func loadRuntime() async {
        let rt: SkyDriveRuntime
        if let makeRuntime { rt = await makeRuntime() }
        else {
            rt = await SkyDriveRuntime.bootstrap(rescanApps: true, scanProgress: { [weak self] done, total in
                guard done == total || done % 8 == 0 else { return }
                DispatchQueue.main.async { MainActor.assumeIsolated { self?.scanDone = done; self?.scanTotal = total } }
            })
            rt.configureModel()
        }
        await onRuntimeReady?(rt)
        self.apps = rt.catalog.entries
        self.isAccessibilityTrusted = rt.axHand.isTrusted()
        self.isMicAuthorized = WarmMicrophone.authorizationStatus() == .authorized
        self.traceLogPath = await rt.traceRecorder.logPath() ?? ""
        self.statusMessage = "Словарь: \(apps.count) приложений · Готов"

        let vc = VoiceSessionController(runtime: rt)
        await vc.setCallbacks(
            onInterim: { [weak self] update in
                Task { @MainActor [weak self] in
                    guard self?.isListening == true else { return }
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
                Task { @MainActor in self?.voiceStatus = msg }
            },
            onFailure: { [weak self] message in
                Task { @MainActor in self?.voiceFailed(message) }
            },
            beforeExecution: { [weak self] in
                // The broker may immediately ask for a spoken answer. The first capture is already over.
                self?.isListening = false
                self?.setState(.running)
            }
        )
        voiceController = vc
        runtime = rt
        if makeRuntime == nil { prepareVoice(vc) }
    }

    private func prepareVoice(_ vc: VoiceSessionController) {
        guard preparing == nil, !isVoiceReady else { return }
        preparing = Task {
            defer { self.preparing = nil }
            do {
                let warm = isMicAuthorized && MicWarmPolicy.stored == .always
                _ = try await vc.prepareAll(warmMic: warm)
                isVoiceReady = true
            } catch {
                voiceStatus = "Голос недоступен: \(error.localizedDescription)"
            }
        }
    }

    private func voiceFailed(_ message: String) {
        voiceSessionActive = false          // a broken microphone or model must not restart itself in a loop
        isListening = false
        voiceStatus = message
        statusMessage = message
        interimTranscript = ""
        interimRoutePreview = ""
        setState(.error)
    }

    public func toggleVoiceListening() {
        if isListening || isStartingVoice || voiceSessionActive { stopListeningIfActive() }
        else { requestListening() }
    }

    /// Capture the intent immediately. Closing the panel or submitting text cancels it, even during startup.
    /// `continuous`: the microphone comes back after every command until the user turns it off
    /// (mic button, Esc, hotkey, «Стоп» or typing). A spoken «да» for a question passes false.
    public func requestListening(continuous: Bool = true) {
        if continuous { voiceSessionActive = true }
        guard !isListening, starting == nil else { return }
        isStartingVoice = true
        starting = Task {
            defer {
                if !Task.isCancelled { starting = nil; isStartingVoice = false }
            }
            await stopping?.value
            guard !Task.isCancelled else { return }
            await bootstrap()
            guard !Task.isCancelled, let vc = voiceController else { return }
            let granted = await WarmMicrophone.requestPermission()
            guard !Task.isCancelled else { return }
            isMicAuthorized = granted
            guard granted else { voiceFailed(MicrophoneError.permissionDenied.localizedDescription); return }
            prepareVoice(vc)
            await preparing?.value
            guard !Task.isCancelled else { return }
            guard isVoiceReady else { voiceFailed(voiceStatus); return }
            interimTranscript = ""
            interimRoutePreview = ""
            do {
                let ms = try await vc.startListening()
                guard !Task.isCancelled else { return }
                isListening = true
                statusMessage = String(format: "Слушаю… (старт %.2f мс)", ms)
                setState(.listening)
            } catch {
                if !Task.isCancelled { voiceFailed(error.localizedDescription) }
            }
        }
    }

    public func stopListeningIfActive() {
        voiceSessionActive = false
        guard isListening || isStartingVoice else { return }
        starting?.cancel()
        starting = nil
        isStartingVoice = false
        isListening = false
        interimTranscript = ""
        interimRoutePreview = ""
        if let vc = voiceController {
            let previous = stopping
            stopping = Task { await previous?.value; await vc.stopListening() }
        }
        if uiState == .listening { setState(.ready) }
    }

    public func inputClosed() {
        stopListeningIfActive()
        if runtime == nil { currentRunTask?.cancel(); setState(.ready) }
    }

    private func handleVoiceOutcome(_ outcome: VoiceCommandOutcome) {
        self.isListening = false
        if outcome.answeredConfirmation {
            interimTranscript = ""
            interimRoutePreview = ""
            if uiState == .listening { setState(.running) }
            // A call goes on after the answer: only the mic button hangs up.
            if voiceSessionActive { requestListening(continuous: false) }
            return
        }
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
            switch exec.trace.status {
            case .succeeded, .cancelled, .requiresConfirmation:
                self.setState(.ready)
            case .failed, .running:
                self.setState(.error)
            }
        } else {
            if case .aborted = outcome.selfCorrection {
                self.statusMessage = "Отменено самопоправкой: «\(outcome.rawTranscript)»"
            }
            self.setState(.ready)
        }
        // Hands-free: the next phrase is heard without pressing anything again.
        if voiceSessionActive { requestListening(continuous: false) }
    }

    public func microphoneDenied() { voiceFailed(MicrophoneError.permissionDenied.localizedDescription) }

    /// Applies a changed MicWarmPolicy immediately instead of waiting for the next recording.
    public func applyMicWarmPolicy(_ policy: MicWarmPolicy) {
        guard let vc = voiceController, !isListening, !isStartingVoice else { return }
        Task {
            let mic = await vc.microphone
            switch policy {
            case .auto:
                if mic.isWarm && !mic.isRecording { mic.stopEngine() }
            case .always:
                if isMicAuthorized && !mic.isWarm { _ = try? mic.warmUp() }
            }
        }
    }

    public func refreshPermissions() {
        isMicAuthorized = WarmMicrophone.authorizationStatus() == .authorized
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
        guard startup == nil, preparing == nil, !isListening, !isStartingVoice,
              uiState != .running, agentPhase == .idle else { return }
        let old = voiceController
        runtime = nil
        voiceController = nil
        isVoiceReady = false
        Task {
            if let old { await old.stopListening(); let mic = await old.microphone; mic.stopEngine() }
            await bootstrap()
        }
    }

    public func executeCurrentInput() {
        let command = inputText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !command.isEmpty else { return }
        execute(command: command)
    }

    public func execute(command: String) {
        stopListeningIfActive()
        // A typed «да» / «нет» answers the open question; it is not a command.
        if let runtime, runtime.broker.pending != nil, runtime.broker.handleSpoken(command) { inputText = ""; return }
        currentRunTask?.cancel()
        setState(.running)
        statusMessage = "Выполняю: «\(command)»…"

        currentRunTask = Task { [weak self] in
            guard let self, !Task.isCancelled else { return }
            await self.bootstrap()
            await self.stopping?.value
            guard !Task.isCancelled, let runtime = self.runtime else { return }
            let outcome = await runtime.run(command: command)
            guard !Task.isCancelled else { return }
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

    public func waitForCurrentCommand() async { await currentRunTask?.value }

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
        // «Стоп» ends the task, not the call: the microphone comes back for the next phrase.
        if !voiceSessionActive { stopListeningIfActive() }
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

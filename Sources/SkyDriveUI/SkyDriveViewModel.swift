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
    @Published public var statusMessage: String = "Готов (⌥Space — голос/ввод, Enter — выполнить)"
    @Published public var voiceStatus: String = "Голос: инициализация…"
    @Published public var interimTranscript: String = ""
    @Published public var interimRoutePreview: String = ""
    @Published public var isVoiceReady: Bool = false
    @Published public var isMicAuthorized: Bool = false
    @Published public var traces: [CommandTrace] = []
    @Published public var selectedTraceID: UUID?
    @Published public var latestSnapshot: WindowSnapshot?
    @Published public var apps: [AppEntry] = []
    @Published public var isAccessibilityTrusted: Bool = false
    @Published public var traceLogPath: String = ""
    @Published public var appSearchFilter: String = ""
    /// The one session state (SessionMachine): `uiState`, `isListening`, `isStartingVoice`, `agentPhase` and
    /// `voiceSessionActive` are all read from it, so they can never disagree.
    @Published public private(set) var session: SessionState = .idle
    private var machine = SessionMachine()
    /// The engine is still working. The session forgets that while the mic is open for an answer or the next phrase,
    /// and «Стоп» has to stay on screen regardless.
    @Published public private(set) var engineBusy = false
    /// The last command that «↩ Отменить» would take back, or nil (UndoCenter).
    @Published public private(set) var undoTitle: String?
    /// When the nearest running timer ends (the small island counts down to it); nil when none runs.
    @Published public private(set) var timerEnd: Date?
    /// Progress of the application scan (first launch shows it).
    @Published public var scanDone = 0
    @Published public var scanTotal = 0

    public private(set) var runtime: SkyDriveRuntime?
    public private(set) var voiceController: VoiceSessionController?
    private var currentRunTask: Task<Void, Never>?
    /// The stop that is still on its way to the engine: a new command waits for it, or the stop would end that one too.
    private var stopTask: Task<Void, Never>?
    /// What a command's life looks and sounds like (tickets, stale outcomes, one result, one cue).
    public let interaction: InteractionModel
    /// The result of the last command while it is worth showing.
    @Published public private(set) var result: ResultPresentation?
    private var resultExpiry: Task<Void, Never>?
    private var startup: Task<Void, Never>?
    private var appsWatcher: DirectoryWatcher?
    private var preparing: Task<Void, Never>?
    private var starting: Task<Void, Never>?
    private var stopping: Task<Void, Never>?
    /// Hands-free mode: on from the hotkey or the mic button until the user turns it off (mirrors the machine).
    @Published public private(set) var voiceSessionActive = false
    /// Push-to-talk: the hotkey was let go before the microphone was up; the phrase ends as soon as it is.
    private var releasePending = false

    // MARK: state, read from the machine

    public var uiState: AgentUIState {
        switch machine.state {
        case .idle, .startingMic: return .ready
        case .listening, .awaitingConfirmation(listening: true): return .listening
        case .routing, .executing, .awaitingConfirmation, .stopping: return .running
        case .error: return .error
        }
    }

    /// Set by tests and the UI previews only; the voice controller drives it through the machine.
    public var isListening: Bool {
        get { machine.isListening }
        set {
            if newValue {
                send(.micRequested(.once))
                send(.micStarted)
            } else if machine.isListening {
                send(.captureEnded)
            }
        }
    }

    public var isStartingVoice: Bool { machine.isStartingMic }

    /// What the agent is doing now: the oval under the notch and the menu bar icon follow it. The engine's phase
    /// events come in through the setter (the overlay); a late one for a run that is over changes nothing.
    public var agentPhase: AgentPhase {
        get { machine.agentPhase }
        set { send(.engine(newValue)) }
    }

    /// The machine moves; the published flags follow; `onStateChanged` hears when the coarse UI state changes.
    private func send(_ event: SessionEvent) {
        switch event {
        case .engine(.thinking), .engine(.acting), .engine(.awaitingConfirmation): engineBusy = true
        case .engine(.idle), .runFinished, .stopRequested: engineBusy = false
        default: break
        }
        let before = uiState
        guard machine.send(event) else { return }
        session = machine.state
        if voiceSessionActive != machine.callActive {
            voiceSessionActive = machine.callActive
            interaction.sounds.call(started: voiceSessionActive)
            // The mic button started or ended a voice session: the agent's memory follows it.
            if let conversation = runtime?.engine.conversation {
                if voiceSessionActive { conversation.beginSession() } else { conversation.endSession() }
            }
        }
        if uiState != before { onStateChanged?(uiState) }
    }

    /// UI previews (docs, screenshots): show a state directly.
    func preview(_ state: SessionState) {
        machine = SessionMachine(state: state)
        session = state
    }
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
    /// A current command finished (never for a stale or stopped one).
    public var onResult: ((ResultPresentation) -> Void)?
    /// «Стоп» was pressed: whatever the run has on screen goes away.
    public var onStopped: (() -> Void)?

    /// What the island says and offers right now.
    public var island: IslandContent {
        IslandContent.make(session: session, stepCaption: stepCaption, stepIndex: stepIndex, stepTotal: stepTotal,
                           connectionSlow: connectionSlow, result: result, engineBusy: engineBusy)
    }
    /// The runtime exists (apps scanned, store open); voice is still loading after this.
    public var onRuntimeReady: (@MainActor (SkyDriveRuntime) async -> Void)?

    /// An injected runtime owns its configuration. Headless runs never touch Keychain or warm the microphone.
    public init(makeRuntime: (@MainActor () async -> SkyDriveRuntime)? = nil, sounds: SoundDirector? = nil) {
        self.makeRuntime = makeRuntime
        let director = sounds ?? Sounds.director
        self.interaction = InteractionModel(sounds: director)
        director.micCapturing = { [weak self] in self?.machine.state.isMicOn ?? false }
        director.callActive = { [weak self] in self?.voiceSessionActive ?? false }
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
            // The saved list of apps opens the app at once (the first launch has none and reads the disk, with progress);
            // the disk is read again in the background, and a changed list takes effect when the agent is idle.
            let force = forceNextScan
            forceNextScan = false
            rt = await SkyDriveRuntime.bootstrap(rescanApps: force, scanProgress: { [weak self] done, total in
                guard done == total || done % 8 == 0 else { return }
                DispatchQueue.main.async { MainActor.assumeIsolated { self?.scanDone = done; self?.scanTotal = total } }
            })
            rt.configureModel()
        }
        await onRuntimeReady?(rt)
        if makeRuntime == nil {
            TimerCenter.shared.onChange = { [weak self] in
                let end = TimerCenter.shared.nextFireDate
                Task { @MainActor in self?.timerEnd = end }
            }
            refreshAppsInBackground(rt)
            watchApplicationFolders()
            // Exchange rates are refreshed once in half a day, when the person allows the outside network at all.
            if ModelSettings.load().providerEnabled { Task.detached(priority: .background) { await CurrencyRatesFetch.refreshIfStale() } }
        }
        self.apps = rt.catalog.entries
        self.isAccessibilityTrusted = rt.axHand.isTrusted()
        self.isMicAuthorized = WarmMicrophone.authorizationStatus() == .authorized
        self.traceLogPath = await rt.traceRecorder.logPath() ?? ""
        self.statusMessage = "Готово к работе"
        rt.engine.undo.onChange = { [weak self] entry in
            DispatchQueue.main.async { MainActor.assumeIsolated { self?.undoTitle = entry?.title } }
        }
        self.undoTitle = rt.undoTitle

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
                self?.voiceRunBegan()
            }
        )
        voiceController = vc
        runtime = rt
        // Loading the voice models is only done when they are already on disk: a person who only types must not start a
        // 460 MB download behind their back (the first press of the microphone offers it).
        if makeRuntime == nil, VoiceModels.isInstalled { prepareVoice(vc) }
    }

    /// An app installed or removed since the list was saved: the list is read again off the main thread, saved for the next
    /// start, and the agent restarts on it as soon as nothing is running.
    private func refreshAppsInBackground(_ rt: SkyDriveRuntime) {
        Task { [weak self] in
            guard await rt.rescanApplicationsIfChanged() else { return }
            self?.applyChangedApps()
        }
    }

    /// An app installed or removed while the agent runs shows up in a few seconds: the same background read as at the start.
    private func watchApplicationFolders() {
        appsWatcher?.stop()
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        appsWatcher = DirectoryWatcher(paths: ["/Applications", home + "/Applications"]) { [weak self] in
            Task { @MainActor in
                guard let self, let rt = self.runtime else { return }
                self.refreshAppsInBackground(rt)
            }
        }
    }

    private func applyChangedApps() {
        if uiState == .running || agentPhase != .idle || isListening || isStartingVoice {
            // Not now: try again in a minute (the new list is already saved, the next start has it anyway).
            Task { [weak self] in
                try? await Task.sleep(for: .seconds(60))
                self?.applyChangedApps()
            }
            return
        }
        restartRuntime(forceScan: false)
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
        voiceStatus = message
        statusMessage = message
        interimTranscript = ""
        interimRoutePreview = ""
        send(.micFailed(message))           // ends the call too: a broken microphone must not restart itself in a loop
    }

    public func toggleVoiceListening() {
        if isListening || isStartingVoice || voiceSessionActive { stopListeningIfActive() }
        else { requestListening() }
    }

    /// Capture the intent immediately. Closing the panel or submitting text cancels it, even during startup.
    /// `continuous`: the microphone comes back after every command until the user turns it off
    /// (mic button, Esc, hotkey, «Стоп» or typing). A spoken «да» for a question passes false.
    public func requestListening(continuous: Bool = true) {
        startListening(mode: continuous ? .handsFree : .once)
    }

    private func startListening(mode: ListenMode) {
        // A question is on screen: this microphone is for its answer, whatever order the events came in.
        if let rt = runtime, rt.broker.pending != nil { send(.engine(.awaitingConfirmation)) }
        guard !isListening, starting == nil else {
            if mode == .handsFree { send(.micRequested(.handsFree)) }   // only turns the call on
            return
        }
        send(.micRequested(mode))
        guard machine.state.isMicOn else { return }
        if mode != .pushToTalk { releasePending = false }     // a release left over from a held key that never got a microphone
        // A held key that answers a question: the «да» ends on a pause as well, so a key let go before the microphone
        // was up cannot leave it open for ever.
        var answering = false
        if case .awaitingConfirmation = machine.state { answering = true }
        let held = mode == .pushToTalk && !answering
        starting = Task {
            defer {
                if !Task.isCancelled {
                    starting = nil
                    // Ended without a microphone (no controller, cancelled start): not «starting» for ever.
                    if case .startingMic = machine.state { send(.captureEnded) }
                }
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
                _ = try await vc.startListening(pushToTalk: held)
                guard !Task.isCancelled else { return }
                send(.micStarted)
                statusMessage = held ? "Слушаю, пока держите клавишу" : "Слушаю…"
                if releasePending {
                    // The key was let go while the microphone was starting: the phrase ends now.
                    releasePending = false
                    Task { await vc.finishNow() }      // not awaited here: the phrase's run must not be this task's child
                }
            } catch {
                if !Task.isCancelled { voiceFailed(error.localizedDescription) }
            }
        }
    }

    public func stopListeningIfActive() {
        // During execution the stop listener can own the microphone even though
        // the session state is .acting rather than .listening.
        let micWasOn = machine.state.isMicOn || starting != nil || voiceSessionActive
        send(.micClosed)                    // ends the call as well
        releasePending = false
        guard micWasOn else { return }
        starting?.cancel()
        starting = nil
        interimTranscript = ""
        interimRoutePreview = ""
        if let vc = voiceController {
            let previous = stopping
            stopping = Task { await previous?.value; await vc.stopListening() }
        }
    }

    public func inputClosed() {
        stopListeningIfActive()
        if runtime == nil { currentRunTask?.cancel(); send(.runFinished(error: nil)) }
    }

    // MARK: push-to-talk

    /// `skydrive.pushToTalk`: the hotkey is held to speak and let go to run.
    public var pushToTalkEnabled: Bool { PushToTalk.enabled }

    /// Hotkey down in push-to-talk mode: the microphone listens with no end on pauses.
    public func beginPushToTalk() {
        guard !machine.state.isMicOn else { return }
        releasePending = false
        startListening(mode: .pushToTalk)
    }

    /// Hotkey up: the phrase ends now and runs at once, without waiting for a pause.
    public func endPushToTalk() {
        switch machine.state {
        case .startingMic(.pushToTalk):
            releasePending = true
        case .listening(.pushToTalk), .awaitingConfirmation(listening: true):
            // An answer to a question is listened to as well (its state does not keep the mode): let go ends it.
            if starting != nil { releasePending = true }
            else if let vc = voiceController { Task { await vc.finishNow() } }
        default:
            break
        }
    }

    // MARK: undo

    /// «↩ Отменить», ⌘Z in the island: the last reversible command comes back the way it was.
    public func undoLast() {
        guard let runtime, runtime.broker.pending == nil else { return }
        stopListeningIfActive()
        let previous = currentRunTask
        previous?.cancel()
        let ticket = beginRun(voice: false)
        interaction.closeEvents()
        send(.commandSubmitted)
        statusMessage = "Возвращаю как было…"
        currentRunTask = Task { [weak self] in
            await previous?.value
            await self?.stopTask?.value
            guard let self, !Task.isCancelled else { return }
            self.interaction.openEvents(for: ticket)
            guard let outcome = await runtime.undo() else {
                guard !Task.isCancelled else { return }
                self.statusMessage = "Нечего отменять"
                self.send(.runFinished(error: nil))
                return
            }
            guard !Task.isCancelled else { return }
            self.record(outcome)
            self.conclude(self.interaction.complete(ticket, trace: outcome.trace.id, facts: RunFacts(outcome)))
        }
    }

    private func record(_ outcome: ExecutionOutcome) {
        traces.insert(outcome.trace, at: 0)
        if traces.count > 200 { traces.removeLast(traces.count - 200) }
        selectedTraceID = outcome.trace.id
        if let snap = outcome.snapshot { latestSnapshot = snap }
    }

    private func beginRun(voice: Bool) -> RunGate.Ticket {
        clearResult()
        clearStep()
        return interaction.submit(voice: voice)
    }

    /// A spoken phrase goes to the router: it gets its ticket before anything runs.
    private func voiceRunBegan() {
        send(.phraseHeard)
        let ticket = beginRun(voice: true)
        interaction.openEvents(for: ticket)
    }

    /// The current run's result: status line, island, machine. A nil (stale) one changes nothing on screen.
    private func conclude(_ shown: ResultPresentation?) {
        guard let shown else { return }
        show(shown)
        switch shown.kind {
        case .failed, .partial: send(.runFinished(error: statusMessage))
        default: send(.runFinished(error: nil))
        }
        onResult?(shown)
    }

    private func show(_ shown: ResultPresentation) {
        result = shown
        statusMessage = shown.kind == .failed ? shown.detail ?? shown.title : shown.title
        // A result takes no focus, so VoiceOver is told about it.
        if let app = NSApp {
            NSAccessibility.post(element: app, notification: .announcementRequested,
                                 userInfo: [.announcement: statusMessage, .priority: NSAccessibilityPriorityLevel.high.rawValue])
        }
        resultExpiry?.cancel()
        let seconds: Double
        switch shown.kind {
        case .done, .answer, .draft: seconds = 8
        default: seconds = 20
        }
        resultExpiry = Task { [weak self] in
            try? await Task.sleep(for: .seconds(seconds))
            guard !Task.isCancelled else { return }
            self?.clearResult()
        }
    }

    public func clearResult() {
        resultExpiry?.cancel()
        resultExpiry = nil
        interaction.clearResult()
        if result != nil { result = nil }
    }

    /// UI previews: show a result directly.
    func preview(_ shown: ResultPresentation) { result = shown }

    private func handleVoiceOutcome(_ outcome: VoiceCommandOutcome) {
        if outcome.answeredConfirmation {
            interimTranscript = ""
            interimRoutePreview = ""
            send(.answerHeard)
            // A call goes on after the answer: only the mic button hangs up.
            if voiceSessionActive { requestListening(continuous: false) }
            return
        }
        interimTranscript = ""
        interimRoutePreview = ""

        if let exec = outcome.execution {
            // Timings stay in the trace; the screen says what happened, unless the run was stopped or replaced.
            record(exec)
            let ready = exec.trace.events.first { $0.stage == .textReady }?.timestamp ?? exec.trace.startedAt
            if let shown = interaction.completeVoice(textReady: ready, trace: exec.trace.id, facts: RunFacts(exec)) {
                inputText = outcome.finalTranscript
                conclude(shown)
            }
        } else {
            if case .aborted = outcome.selfCorrection { self.statusMessage = "Отменено" }
            send(.captureEnded)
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

    /// The button: the disk is read again before the agent restarts.
    public func rescanApplications() { restartRuntime(forceScan: true) }

    private var forceNextScan = false

    /// New own commands are read by the library when the agent starts: it restarts, if nothing is running right now.
    /// False when it is busy (the person is told to try again).
    @discardableResult
    public func reloadCommands() -> Bool { restartRuntime(forceScan: false) }

    @discardableResult
    private func restartRuntime(forceScan: Bool) -> Bool {
        guard startup == nil, preparing == nil, !isListening, !isStartingVoice,
              uiState != .running, agentPhase == .idle else { return false }
        forceNextScan = forceScan
        let old = voiceController
        runtime = nil
        voiceController = nil
        isVoiceReady = false
        Task {
            if let old { await old.stopListening(); let mic = await old.microphone; mic.stopEngine() }
            await bootstrap()
        }
        return true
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
        let previous = currentRunTask
        previous?.cancel()
        let ticket = beginRun(voice: false)
        interaction.closeEvents()           // the replaced run's last words are not this command's
        send(.commandSubmitted)
        statusMessage = "Выполняю: «\(command)»…"

        currentRunTask = Task { [weak self] in
            await previous?.value
            guard let self, !Task.isCancelled else { return }
            await self.bootstrap()
            await self.stopping?.value
            await self.stopTask?.value
            guard !Task.isCancelled, let runtime = self.runtime else { return }
            self.interaction.openEvents(for: ticket)
            let outcome = await runtime.run(command: command)
            guard !Task.isCancelled else { return }
            self.record(outcome)
            self.conclude(self.interaction.complete(ticket, trace: outcome.trace.id, facts: RunFacts(outcome)))
            self.refreshPermissions()
        }
    }

    public func waitForCurrentCommand() async { await currentRunTask?.value }

    public func captureSnapshotOfPreviousApp() {
        guard let runtime else { return }
        refreshPermissions()
        send(.commandSubmitted)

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
                self.send(.runFinished(error: nil))
            } catch {
                let finished = session.finish(status: .failed, error: error.localizedDescription)
                await runtime.traceRecorder.record(finished)
                self.traces.insert(finished, at: 0)
                self.selectedTraceID = finished.id
                self.statusMessage = UserMessage.error(error.localizedDescription)
                self.send(.runFinished(error: self.statusMessage))
            }
        }
    }

    public func clickSnapshotRef(_ ref: Int) {
        execute(command: "нажми @\(ref)")
    }

    public func stopExecution() {
        interaction.stop()
        currentRunTask?.cancel()
        // «Стоп» ends the task, not the call: the microphone comes back for the next phrase.
        if !voiceSessionActive { stopListeningIfActive() }
        if let runtime {
            let earlier = stopTask
            stopTask = Task { await earlier?.value; await runtime.stop() }   // engine and model request together
        }
        clearStep()
        if let stopped = interaction.result { show(stopped) }
        send(.stopRequested)
        send(.stopped)
        onStopped?()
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
}

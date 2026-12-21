import AppKit
import Combine
import SkyDriveCore
import SkyDriveUI
import SwiftUI

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate, NSWindowDelegate {
    private var statusItem: NSStatusItem?
    private var hotKey: GlobalHotKey?
    private let viewModel: SkyDriveViewModel

    init(viewModel: SkyDriveViewModel = SkyDriveViewModel()) {
        self.viewModel = viewModel
        super.init()
    }
    private let overlay = OverlayController()
    private let stopMonitor = StopMonitor()
    private var monitorOffWork: DispatchWorkItem?
    private var pill: NotchPill?
    private var settingsWindow: NSWindow?
    private var settingsModel: SettingsModel?
    private var setupModel: SetupModel?
    private var setupWindow: NSWindow?
    private let updates = UpdateController()
    private var journalWindow: NSWindow?
    private var visionItem: NSMenuItem?
    private var visionWatch: AnyCancellable?
    private var visionActivity: AnyCancellable?
    private var dryRunItem: NSMenuItem?
    private var recordingItem: NSMenuItem?
    private var commandItem: NSMenuItem?
    private let routinesMenu = NSMenu(title: "Мои сценарии")
    private var stopItem: NSMenuItem?
    private var spaceObserver: NSObjectProtocol?
    private var callWatch: AnyCancellable?
    private var soundedTrace: UUID?
    private var soundsItem: NSMenuItem?
    private var statsItem: NSMenuItem?
    private var offlineItem: NSMenuItem?
    private var statsWatch: AnyCancellable?
    private var countedTrace: UUID?
    private var activateObserver: NSObjectProtocol?

    func applicationDidFinishLaunching(_ notification: Notification) {
        // «Без подтверждений» stays off unless the person turns it on in Settings: sending and deleting ask (MVP-1).
        ScriptHand.isolatesAppScripts = true         // scripts for other apps run in a watched process, never on the main thread

        // Two launches in a row that died within seconds: the settings that can cause it go to the safe state first,
        // so the app comes up and says so, instead of dying the same way again.
        let earlyDeaths = CrashGuard.begin()
        var safeModeNote: [String]?
        if CrashGuard.needsSafeMode(streak: earlyDeaths) {
            var s = ModelSettings.load()
            s.providerEnabled = false
            s.save()
            UserDefaults.standard.set(false, forKey: LiveScreenController.defaultsKey)
            UserDefaults.standard.set(false, forKey: "skydrive.pushToTalk")
            UserDefaults.standard.set(false, forKey: "skydrive.dryRun")
            CrashGuard.markHealthy()
            safeModeNote = ["Прошлые запуски закрылись сразу", "Модель и зрение отключены. Их можно включить в настройках."]
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + CrashGuard.probation) { CrashGuard.markHealthy() }
        // A Dock icon: the app can always be found, opened and quit like any other.
        NSApp.setActivationPolicy(.regular)
        PermissionCenter.promptsEnabled = true
        AppActivationTracker.shared.start()
        setupMainMenu()
        setupStatusItem()
        let vision = LiveScreenController.shared
        vision.launch()
        visionWatch = vision.$status.receive(on: RunLoop.main).sink { [weak self] _ in
            self?.refreshStatusIcon()
        }
        visionActivity = viewModel.$session.combineLatest(viewModel.$interimTranscript)
            .map { session, partial in
                switch session {
                case .routing, .executing: return true
                case .listening: return !partial.isEmpty
                default: return false
                }
            }.removeDuplicates().sink { active in vision.setWorking(active) }
        let p = NotchPill(viewModel: viewModel)
        p.onLayoutChange = { [weak self] in self?.overlay.layoutChanged() }
        p.onToggleMic = { [weak self] in self?.micPressed() }
        p.onExpandFromIdle = { [weak self] in self?.openPill(startVoice: true) }
        p.onClosed = { [weak self] in self?.viewModel.inputClosed() }
        pill = p
        overlay.onScreensChanged = { [weak self] in self?.pill?.reposition() }
        applyHotkey()

        let wsCenter = NSWorkspace.shared.notificationCenter
        spaceObserver = wsCenter.addObserver(forName: NSWorkspace.activeSpaceDidChangeNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.pill?.applyIdleMode() }
        }
        activateObserver = wsCenter.addObserver(forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.pill?.applyIdleMode() }
        }

        viewModel.onStateChanged = { [weak self] state in
            guard let self else { return }
            self.refreshStatusIcon()
            if state == .listening { self.pill?.phaseChanged(.listening) }
            self.soundResult(state)
        }
        connectRuntime()
        // Every finished command is counted once: on the Mac or through a service (numbers only, never the text).
        statsWatch = viewModel.$traces.dropFirst().sink { [weak self] traces in
            MainActor.assumeIsolated {
                guard let self, let t = traces.first, t.id != self.countedTrace else { return }
                self.countedTrace = t.id
                UsageStats.record(t)
                // Only the final trace reaches the UI, after local recovery and provider fallback.
                if t.status == .failed, !self.overlay.justPinned {
                    self.overlay.showNote([StatusLine.text(for: t)], seconds: 7)
                }
            }
        }
        // A voice call has a beginning and an end you can hear.
        callWatch = viewModel.$voiceSessionActive.removeDuplicates().dropFirst().sink { on in
            MainActor.assumeIsolated { Sounds.play(on ? .callStart : .callEnd) }
        }

        // Stop: the «Стоп» capsule, Esc Esc, and the menu all end the same run.
        overlay.onStop = { [weak self] in self?.viewModel.stopExecution() }
        stopMonitor.onDoubleEsc = { [weak self] in self?.viewModel.stopExecution() }
        overlay.onPhase = { [weak self] phase in self?.phaseChanged(phase) }
        overlay.onStep = { [weak self] i, n, caption in self?.viewModel.showStep(index: i, total: n, caption: caption) }
        overlay.onConnection = { [weak self] slow in self?.viewModel.connectionSlow = slow }

        // «Да» / «Нет»: the card, Return / Esc and the voice all answer the same question.
        overlay.onAnswer = { [weak self] yes in
            _ = self?.viewModel.runtime?.broker.answer(yes: yes)
        }
        // «Отменить» on the card does the same as saying «отмени»: the last command is taken back.
        overlay.onUndo = { [weak self] in self?.viewModel.execute(command: "отмени") }
        // Items unticked on a list card are what the answer leaves out, whether «да» is pressed, said or typed.
        overlay.onSelectionChanged = { [weak self] unticked in self?.viewModel.runtime?.broker.setUnticked(unticked) }
        overlay.onOpenPermission = { title in
            if let kind = PermissionKind.kind(forTitle: title) { PermissionCenter.shared.openSettings(kind) }
        }

        if let safeModeNote { DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in self?.overlay.showNote(safeModeNote, seconds: 12) } }
        VoiceInstaller.shared.onInstalled = { [weak self] in self?.overlay.showNote(["Голос готов"], seconds: 3) }
        Task { await viewModel.bootstrap() }
        // The setup screen opens once, on the first launch. After that nothing is forced: a missing permission is asked for
        // in place, when a command needs it, and the Dock icon opens this screen again.
        if !SetupModel.isDone { showSetup() } else { pill?.showIdleIfNeeded() }
        updates.canRestartNow = { [weak self] in
            guard let self else { return false }
            return self.viewModel.agentPhase == .idle && self.viewModel.uiState != .running && !self.viewModel.isListening
                && self.setupWindow?.isVisible != true
        }
        updates.onNote = { [weak self] line in self?.overlay.showNote([line], seconds: 6) }
        updates.start()
    }

    /// Everything that needs the runtime, as soon as it exists.
    private func connectRuntime(headless: Bool = false) {
        viewModel.onRuntimeReady = { [weak self] rt in
            guard let self else { return }
            if !headless {
                await rt.setEvents(self.overlay.sink)
                let overlay = self.overlay
                await rt.engine.setPresenter { rect, caption, click in await overlay.reach(rect, caption: caption, click: click) }
            }
            await rt.engine.configure(activityGate: .some(self.stopMonitor.gate))
            self.connectBroker(rt)
        }
    }

    private func connectBroker(_ rt: SkyDriveRuntime) {
        rt.broker.onWaiting = { [weak self] _ in
            DispatchQueue.main.async { MainActor.assumeIsolated { self?.questionAsked() } }
        }
        rt.broker.onResolved = { [weak self] _ in
            DispatchQueue.main.async { MainActor.assumeIsolated { self?.questionResolved() } }
        }
    }

    private final class OpenProbe: Sendable {
        private let calls = Guarded<[String]>([])
        func intercept(_ event: HandIntercept) -> Bool {
            calls.withLock { list in
                if case .openApp(let app) = event { list.append(app.bundleID) }
                else { list.append("unexpected") }
            }
            return true
        }
        func openedOnly(_ id: String) -> Bool { calls.withLock { $0 == [id] } }
    }

    /// A fixed, non-interactive probe: no windows, capture, prompts, model, persistent history or app launch.
    static func selftest(_ command: String) async -> Bool {
        if command == "фокус" { return await AgentSelfTest.run() }
        guard command == "открой Brave" else { return false }
        let rt = await SkyDriveRuntime.bootstrap(databasePath: ":memory:", traceLogURL: nil,
                                                 stepLogURL: nil, includeUserCommands: false)
        await rt.setDryRun(false, persist: false)
        let hand = await rt.engine.urlHand
        let probe = OpenProbe()
        hand.interceptor = { probe.intercept($0) }
        // Fail closed even if the command library was changed to map this phrase to another operation.
        guard let plan = rt.router.route(command), plan.routeName == "app.open", plan.steps.count == 1,
              case .openApp(let app) = plan.steps[0].action, app.bundleID.lowercased() == "com.brave.browser"
        else { print("FAIL: expected a single app.open for installed Brave"); return false }
        let vm = SkyDriveViewModel(makeRuntime: { rt })
        let delegate = AppDelegate(viewModel: vm)
        defer { withExtendedLifetime(delegate) {} }
        delegate.connectRuntime(headless: true)
        vm.inputText = command
        vm.executeCurrentInput() // deliberately submit before bootstrap finishes
        await vm.waitForCurrentCommand()
        guard let trace = vm.traces.first, vm.traces.count == 1, trace.status == .succeeded,
              trace.routeName == "app.open", trace.textToFirstActionMs != nil,
              probe.openedOnly(app.bundleID), trace.modelCalls == 0,
              await rt.engine.activityGate != nil, !rt.hasModel
        else { print("FAIL: no intercepted app.open"); return false }
        print("PASS app.open \(app.bundleID) intercepted=1 model=off traces=1")
        return true
    }

    // MARK: voice answer and phases

    /// A spoken command that needs «да»: the microphone opens by itself for the answer.
    private func questionAsked() {
        guard let rt = viewModel.runtime, rt.broker.pending != nil, rt.lastRunWasVoice else { return }
        viewModel.requestListening(continuous: false)
    }

    private func questionResolved() {
        overlay.dismissQuestion()
        // Only the one-off listening for the answer ends here; a call (voice session) keeps going.
        if !viewModel.voiceSessionActive { viewModel.stopListeningIfActive() }
    }

    /// The input monitor (Esc Esc, pause on the user's own mouse and keys) lives only while the agent works.
    /// Input Monitoring is asked for the first time a run needs it.
    /// Done or failed: once per command, for the newest trace.
    private func soundResult(_ state: AgentUIState) {
        guard state == .ready || state == .error, let t = viewModel.traces.first, t.id != soundedTrace,
              Date().timeIntervalSince(t.startedAt) < 120 else { return }
        soundedTrace = t.id
        switch t.status {
        case .succeeded: Sounds.play(.done)
        case .failed: Sounds.play(.error)
        default: break
        }
    }

    private func phaseChanged(_ phase: AgentPhase) {
        let before = viewModel.agentPhase
        if phase == .awaitingConfirmation, before != .awaitingConfirmation { Sounds.play(.question) }
        if (phase == .thinking || phase == .acting), before == .idle || before == .listening { Sounds.play(.heard) }
        viewModel.agentPhase = phase
        if phase == .idle { viewModel.clearStep() }
        refreshStatusIcon()
        pill?.phaseChanged(phase)
        switch phase {
        case .thinking, .acting, .awaitingConfirmation:
            monitorOffWork?.cancel(); monitorOffWork = nil
            stopMonitor.start(requestPermission: true)
        case .idle:
            monitorOffWork?.cancel()
            let work = DispatchWorkItem { [weak self] in MainActor.assumeIsolated { self?.stopMonitor.stop() } }
            monitorOffWork = work
            DispatchQueue.main.asyncAfter(deadline: .now() + 3, execute: work)
        case .listening:
            break
        }
    }

    // MARK: menu bar

    private func setupStatusItem() {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        item.button?.image = statusSymbol("waveform")
        let menu = NSMenu()
        menu.delegate = self
        menu.autoenablesItems = false
        let command = NSMenuItem(title: "Команда", action: #selector(togglePill), keyEquivalent: " ")
        command.target = self
        commandItem = command
        let stop = NSMenuItem(title: "Остановить", action: #selector(stopAll), keyEquivalent: "")
        stop.target = self
        stopItem = stop
        let vision = NSMenuItem(title: "Зрение активного окна", action: #selector(toggleVision), keyEquivalent: "")
        vision.target = self
        visionItem = vision
        let dry = NSMenuItem(title: "Пробный запуск", action: #selector(toggleDryRun), keyEquivalent: "")
        dry.target = self
        dryRunItem = dry
        let rec = NSMenuItem(title: "Видно на записи экрана", action: #selector(toggleRecordingVisibility), keyEquivalent: "")
        rec.target = self
        recordingItem = rec
        let journal = NSMenuItem(title: "Журнал…", action: #selector(showJournal), keyEquivalent: "")
        journal.target = self
        let settings = NSMenuItem(title: "Настройки…", action: #selector(showSettings), keyEquivalent: ",")
        settings.target = self
        let sounds = NSMenuItem(title: "Звуки", action: #selector(toggleSounds), keyEquivalent: "")
        sounds.target = self
        soundsItem = sounds
        let setup = NSMenuItem(title: "Настройка доступа…", action: #selector(showSetup), keyEquivalent: "")
        setup.target = self
        let update = NSMenuItem(title: "Проверить обновления", action: #selector(checkUpdates), keyEquivalent: "")
        update.target = self
        let quit = NSMenuItem(title: "Выйти", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        let stats = NSMenuItem(title: "", action: nil, keyEquivalent: "")
        stats.isEnabled = false
        statsItem = stats
        let offline = NSMenuItem(title: "Только на этом Mac", action: #selector(toggleOffline), keyEquivalent: "")
        offline.target = self
        offlineItem = offline
        let routines = NSMenuItem(title: "Мои сценарии", action: nil, keyEquivalent: "")
        routines.submenu = routinesMenu
        routinesMenu.autoenablesItems = false
        [command, stop, routines, .separator(), stats, offline, vision, .separator(), dry, rec, sounds, journal, setup, settings, update, .separator(), quit].forEach { menu.addItem($0) }
        item.menu = menu
        statusItem = item
    }

    private func refreshRoutines() {
        routinesMenu.removeAllItems()
        let available = viewModel.runtime?.availableRoutines ?? []
        let ready = viewModel.uiState != .running && viewModel.agentPhase == .idle && !viewModel.isListening &&
                    viewModel.runtime?.broker.pending == nil
        for routine in available {
            let name = RoutineCompiler.cleanPhrase(routine.phrase)
            let item = NSMenuItem(title: name, action: #selector(runRoutine(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = routine.id
            item.isEnabled = ready
            item.image = statusSymbol("play.fill")
            routinesMenu.addItem(item)
        }
        if !available.isEmpty { routinesMenu.addItem(.separator()) }
        let edit = NSMenuItem(title: "Обучение и настройка…", action: #selector(openRoutines), keyEquivalent: "")
        edit.target = self
        edit.image = statusSymbol("slider.horizontal.3")
        routinesMenu.addItem(edit)
    }

    @objc private func runRoutine(_ item: NSMenuItem) {
        guard let id = item.representedObject as? String, let runtime = viewModel.runtime,
              let routine = runtime.availableRoutines.first(where: { $0.id == id }),
              viewModel.uiState != .running, viewModel.agentPhase == .idle, runtime.broker.pending == nil else { return }
        viewModel.execute(command: "запусти сценарий " + routine.phrase)
    }

    @objc private func openRoutines() {
        showSettings()
        settingsModel?.selectedTab = .routines
    }

    @objc private func toggleVision() {
        let vision = LiveScreenController.shared
        vision.setByUser(!vision.enabled)
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        let vision = LiveScreenController.shared
        visionItem?.state = vision.enabled ? .on : .off
        visionItem?.title = vision.enabled ? "Зрение · " + vision.status.label : "Зрение активного окна"
        refreshRoutines()
        let spec = HotKeySpec.current
        let key = hotKey?.isRegistered == true ? spec.menuKey : ""
        commandItem?.keyEquivalent = key
        commandItem?.keyEquivalentModifierMask = key.isEmpty ? [] : spec.menuModifiers
        stopItem?.isEnabled = viewModel.uiState == .running || viewModel.agentPhase != .idle
        dryRunItem?.state = UserDefaults.standard.bool(forKey: "skydrive.dryRun") ? .on : .off
        recordingItem?.state = RecordingVisibility.stored ? .on : .off
        soundsItem?.state = Sounds.enabled ? .on : .off
        offlineItem?.state = ModelSettings.load().providerEnabled ? .off : .on
        if let line = UsageStats.summary(UsageStats.today()) {
            statsItem?.title = line
            statsItem?.isHidden = false
        } else {
            statsItem?.isHidden = true
        }
    }

    private func statusSymbol(_ name: String) -> NSImage? {
        let cfg = NSImage.SymbolConfiguration(pointSize: 13.5, weight: .medium)
        let img = NSImage(systemSymbolName: name, accessibilityDescription: "SkyDrive")?.withSymbolConfiguration(cfg)
        img?.isTemplate = true
        return img
    }

    /// The icon says what the agent is doing: listening, thinking, acting, waiting for «да».
    private func refreshStatusIcon() {
        let name: String
        switch viewModel.agentPhase {
        case .awaitingConfirmation: name = "questionmark.circle.fill"
        case .thinking: name = "sparkle"
        case .acting: name = "cursorarrow.motionlines"
        case .listening: name = "mic.fill"
        case .idle:
            if viewModel.isListening { name = "mic.fill" }
            else if viewModel.uiState == .error { name = "exclamationmark.triangle.fill" }
            else if LiveScreenController.shared.status == .active { name = "eye" }
            else { name = "waveform" }
        }
        statusItem?.button?.image = statusSymbol(name)
        let vision = LiveScreenController.shared
        statusItem?.button?.toolTip = vision.enabled ? "SkyDrive · Зрение · " + vision.status.label : "SkyDrive"
    }

    /// Text fields in the settings window need ⌘V / ⌘C; an accessory app has no menu bar of its own, so this is only for the shortcuts.
    private func setupMainMenu() {
        let main = NSMenu()
        let appItem = NSMenuItem(); main.addItem(appItem)
        let app = NSMenu()
        app.addItem(withTitle: "Настройки…", action: #selector(showSettings), keyEquivalent: ",").target = self
        app.addItem(withTitle: "Настройка доступа…", action: #selector(showSetup), keyEquivalent: "").target = self
        app.addItem(withTitle: "Проверить обновления", action: #selector(checkUpdates), keyEquivalent: "").target = self
        app.addItem(.separator())
        app.addItem(withTitle: "Скрыть SkyDrive", action: #selector(NSApplication.hide(_:)), keyEquivalent: "h")
        app.addItem(withTitle: "Выйти из SkyDrive", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        appItem.submenu = app
        let editItem = NSMenuItem(); main.addItem(editItem)
        let edit = NSMenu(title: "Правка")
        edit.addItem(withTitle: "Отменить", action: Selector(("undo:")), keyEquivalent: "z")
        edit.addItem(withTitle: "Вырезать", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        edit.addItem(withTitle: "Копировать", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        edit.addItem(withTitle: "Вставить", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        edit.addItem(withTitle: "Выбрать всё", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        editItem.submenu = edit
        NSApp.mainMenu = main
    }

    // MARK: hotkey and pill

    private func applyHotkey() {
        let spec = HotKeySpec.current
        hotKey = nil
        hotKey = GlobalHotKey(keyCode: spec.keyCode, modifiers: spec.modifiers, onTrigger: { [weak self] in
            Task { @MainActor in self?.hotKeyDown() }
        }, onRelease: { [weak self] in
            Task { @MainActor in self?.hotKeyUp() }
        })
        // The system refused it (taken by another app): the recorded shortcut is dropped and the old one comes back, with a word.
        if hotKey?.isRegistered != true, HotKeySpec.stored() != nil {
            HotKeySpec.store(nil)
            settingsModel?.syncHotkey()
            hotKey = GlobalHotKey(keyCode: HotKeySpec.current.keyCode, modifiers: HotKeySpec.current.modifiers, onTrigger: { [weak self] in
                Task { @MainActor in self?.hotKeyDown() }
            }, onRelease: { [weak self] in
                Task { @MainActor in self?.hotKeyUp() }
            })
            overlay.showNote(["Это сочетание занято другим приложением", "Вернул \(HotKeySpec.current.display)"], seconds: 6)
        }
    }

    /// Push-to-talk (`skydrive.pushToTalk`): held — the microphone listens with no end on pauses; let go — it runs.
    /// Otherwise the hotkey opens and closes the island, as before.
    private func hotKeyDown() {
        guard viewModel.pushToTalkEnabled else { togglePill(); return }
        if pill?.isVisible != true { openPill(startVoice: false) }
        viewModel.beginPushToTalk()
    }

    private func hotKeyUp() {
        guard viewModel.pushToTalkEnabled else { return }
        viewModel.endPushToTalk()
    }

    @objc private func togglePill() {
        if pill?.isVisible == true {
            pill?.hide()
            return
        }
        openPill(startVoice: true)
    }

    private func openPill(startVoice: Bool) {
        viewModel.capturePreviousFrontApp()
        viewModel.refreshPermissions()
        pill?.show()
        // A local voice command needs no provider request. The agent connects only after routing.
        if startVoice {
            if VoiceModels.isInstalled {
                viewModel.requestListening()
            } else {
                // First use of the voice: the model downloads in the background, typing works meanwhile.
                VoiceInstaller.shared.start()
                overlay.showNote(["Скачиваю голосовую модель", "Пока можно печатать команды"], seconds: 6)
            }
        }
    }

    /// The microphone button: a call that is on is ended as always; a first use with no voice model starts the download.
    private func micPressed() {
        if viewModel.isListening || viewModel.isStartingVoice || viewModel.voiceSessionActive || VoiceModels.isInstalled {
            viewModel.toggleVoiceListening()
        } else {
            VoiceInstaller.shared.start()
            overlay.showNote(["Скачиваю голосовую модель", "Пока можно печатать команды"], seconds: 6)
        }
    }

    @objc private func stopAll() { viewModel.stopExecution() }

    @objc private func toggleRecordingVisibility() {
        let on = !RecordingVisibility.stored
        if let settingsModel { settingsModel.visibleInRecordings = on } else { RecordingVisibility.stored = on }
    }

    @objc private func toggleSounds() { Sounds.enabled.toggle() }

    /// One click between «модель разрешена» and «только то, что умеет сам Mac»: nothing leaves the computer.
    @objc private func toggleOffline() {
        if let settingsModel {
            settingsModel.providerEnabled.toggle()
        } else {
            var s = ModelSettings.load()
            s.providerEnabled.toggle()
            s.save()
            viewModel.runtime?.configureModel(settings: s)
        }
    }

    @objc private func toggleDryRun() {
        let on = !UserDefaults.standard.bool(forKey: "skydrive.dryRun")
        if let settingsModel {
            settingsModel.dryRun = on
        } else {
            UserDefaults.standard.set(on, forKey: "skydrive.dryRun")
            Task { await viewModel.runtime?.setDryRun(on, persist: false) }
        }
    }

    // MARK: windows

    @objc private func showSettings() {
        if settingsWindow == nil {
            let model = SettingsModel(viewModel: viewModel)
            model.onHotkeyChanged = { [weak self] in self?.applyHotkey() }
            // While a new shortcut is recorded the old one must not fire: it would open the island instead.
            model.onHotkeyRecording = { [weak self] on in if on { self?.hotKey = nil } else { self?.applyHotkey() } }
            model.onPillModeChanged = { [weak self] in self?.pill?.applyIdleMode() }
            settingsModel = model
            let host = NSHostingController(rootView: SettingsView(model: model))
            let w = NSWindow(contentViewController: host)
            w.title = "Настройки"
            w.appearance = NSAppearance(named: .aqua)
            w.backgroundColor = .white
            w.styleMask = [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView]
            w.contentMinSize = NSSize(width: 800, height: 510)
            w.titlebarAppearsTransparent = true
            w.titleVisibility = .hidden
            w.setContentSize(SettingsView.windowSize)
            w.isReleasedWhenClosed = false
            w.delegate = self
            w.center()
            settingsWindow = w
        }
        settingsModel?.startWatching()
        NSApp.activate(ignoringOtherApps: true)
        settingsWindow?.makeKeyAndOrderFront(nil)
    }

    @objc private func showSetup() {
        if let w = setupWindow {
            setupModel?.startWatching()
            NSApp.activate(ignoringOtherApps: true)
            w.makeKeyAndOrderFront(nil)
            return
        }
        let model = SetupModel(viewModel: viewModel)
        setupModel = model
        let host = NSHostingController(rootView: SetupView(model: model))
        let w = NSWindow(contentViewController: host)
        w.title = "SkyDrive"
        w.titleVisibility = .hidden
        w.styleMask = [.titled, .closable, .miniaturizable, .fullSizeContentView]
        w.titlebarAppearsTransparent = true
        w.isMovableByWindowBackground = true
        w.isReleasedWhenClosed = false
        w.center()
        w.delegate = self
        model.onFinish = { [weak self, weak w] in
            w?.close()
            self?.viewModel.refreshPermissions()
            self?.openPill(startVoice: false)
        }
        setupWindow = w
        NSApp.activate(ignoringOtherApps: true)
        w.makeKeyAndOrderFront(nil)
    }

    func windowWillClose(_ notification: Notification) {
        guard let window = notification.object as? NSWindow else { return }
        if window === setupWindow {
            setupModel?.stopWatching()
            pill?.showIdleIfNeeded()
        } else if window === settingsWindow {
            settingsModel?.stopWatching()
        }
    }

    /// A normal quit is never counted as an early death.
    func applicationWillTerminate(_ notification: Notification) {
        LiveScreenController.shared.shutdown()
        CrashGuard.markHealthy()
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        // The Dock icon opens the app's own window: what is set up, what is missing, «Начать».
        showSetup()
        return true
    }

    func applicationDockMenu(_ sender: NSApplication) -> NSMenu? {
        let menu = NSMenu()
        menu.addItem(withTitle: "Команда", action: #selector(togglePill), keyEquivalent: "").target = self
        menu.addItem(withTitle: "Настройка доступа…", action: #selector(showSetup), keyEquivalent: "").target = self
        menu.addItem(withTitle: "Настройки…", action: #selector(showSettings), keyEquivalent: "").target = self
        menu.addItem(withTitle: "Проверить обновления", action: #selector(checkUpdates), keyEquivalent: "").target = self
        return menu
    }

    @objc private func checkUpdates() { updates.check(manual: true) }

    @objc private func showJournal() {
        if journalWindow == nil {
            let host = NSHostingController(rootView: CommandPanelView(viewModel: viewModel, onDismiss: { [weak self] in self?.journalWindow?.close() }, onQuit: { NSApp.terminate(nil) }))
            let w = NSWindow(contentViewController: host)
            w.title = "Журнал"
            w.styleMask = [.titled, .closable, .miniaturizable, .resizable]
            w.isReleasedWhenClosed = false
            w.center()
            journalWindow = w
        }
        NSApp.activate(ignoringOtherApps: true)
        journalWindow?.makeKeyAndOrderFront(nil)
    }
}

@main
struct SkyDriveAppEntry {
    static func main() {
        if CommandLine.arguments.dropFirst().first == "--selftest" {
            guard CommandLine.arguments.count == 3 else { exit(64) }
            Task { @MainActor in
                let ok = await AppDelegate.selftest(CommandLine.arguments[2])
                exit(ok ? 0 : 1)
            }
            dispatchMain()
        }
        let app = NSApplication.shared
        let delegate = AppDelegate()
        app.delegate = delegate
        withExtendedLifetime(delegate) { app.run() }
    }
}

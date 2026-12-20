import AppKit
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
    private var pill: NotchPill!
    private var settingsWindow: NSWindow?
    private var settingsModel: SettingsModel?
    private var firstRunModel: FirstRunModel?
    private var firstRunWindow: NSWindow?
    private var journalWindow: NSWindow?
    private var dryRunItem: NSMenuItem?
    private var commandItem: NSMenuItem?

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)
        PermissionCenter.promptsEnabled = true
        setupMainMenu()
        setupStatusItem()
        pill = NotchPill(viewModel: viewModel)
        pill.onLayoutChange = { [weak self] in self?.overlay.layoutChanged() }
        pill.onToggleMic = { [weak self] in self?.viewModel.toggleVoiceListening() }
        pill.onClosed = { [weak self] in self?.viewModel.inputClosed() }
        overlay.onScreensChanged = { [weak self] in self?.pill.reposition() }
        applyHotkey()

        viewModel.onStateChanged = { [weak self] state in
            guard let self else { return }
            self.refreshStatusIcon()
            if state == .listening { self.pill.phaseChanged(.listening) }
            if state == .error { self.overlay.showNote([String(self.viewModel.statusMessage.prefix(140))], seconds: 5) }
        }
        connectRuntime()

        // Stop: the «Стоп» capsule, Esc Esc, and the menu all end the same run.
        overlay.onStop = { [weak self] in self?.viewModel.stopExecution() }
        stopMonitor.onDoubleEsc = { [weak self] in self?.viewModel.stopExecution() }
        overlay.onPhase = { [weak self] phase in self?.phaseChanged(phase) }

        // «Да» / «Нет»: the card, Return / Esc and the voice all answer the same question.
        overlay.onAnswer = { [weak self] yes in
            _ = self?.viewModel.runtime?.broker.answer(yes: yes)
        }
        overlay.onOpenPermission = { title in
            if let kind = PermissionKind.kind(forTitle: title) { PermissionCenter.shared.openSettings(kind) }
        }

        Task { await viewModel.bootstrap() }
        if !FirstRunModel.isDone { showFirstRun() }
    }

    /// Everything that needs the runtime, as soon as it exists.
    private func connectRuntime(headless: Bool = false) {
        viewModel.onRuntimeReady = { [weak self] rt in
            guard let self else { return }
            if !headless { await rt.setEvents(self.overlay.sink) }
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

    private final class OpenProbe: @unchecked Sendable {
        private let lock = NSLock()
        private var calls: [String] = []
        func intercept(_ event: HandIntercept) -> Bool {
            lock.withLock {
                if case .openApp(let app) = event { calls.append(app.bundleID) }
                else { calls.append("unexpected") }
            }
            return true
        }
        func openedOnly(_ id: String) -> Bool { lock.withLock { calls == [id] } }
    }

    /// A fixed, non-interactive probe: no windows, capture, prompts, model, persistent history or app launch.
    static func selftest(_ command: String) async -> Bool {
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
        viewModel.requestListening()
    }

    private func questionResolved() {
        overlay.dismissQuestion()
        viewModel.stopListeningIfActive()
    }

    /// The input monitor (Esc Esc, pause on the user's own mouse and keys) lives only while the agent works.
    /// Input Monitoring is asked for the first time a run needs it.
    private func phaseChanged(_ phase: AgentPhase) {
        viewModel.agentPhase = phase
        refreshStatusIcon()
        pill.phaseChanged(phase)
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
        item.button?.image = NSImage(systemSymbolName: "bolt.fill", accessibilityDescription: "SkyDrive")
        let menu = NSMenu()
        menu.delegate = self
        let command = NSMenuItem(title: "Команда", action: #selector(togglePill), keyEquivalent: "")
        command.target = self
        commandItem = command
        let stop = NSMenuItem(title: "Остановить", action: #selector(stopAll), keyEquivalent: "")
        stop.target = self
        let dry = NSMenuItem(title: "Пробный запуск", action: #selector(toggleDryRun), keyEquivalent: "")
        dry.target = self
        dryRunItem = dry
        let journal = NSMenuItem(title: "Журнал…", action: #selector(showJournal), keyEquivalent: "")
        journal.target = self
        let settings = NSMenuItem(title: "Настройки…", action: #selector(showSettings), keyEquivalent: ",")
        settings.target = self
        let quit = NSMenuItem(title: "Выйти", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        [command, stop, .separator(), dry, journal, settings, .separator(), quit].forEach { menu.addItem($0) }
        item.menu = menu
        statusItem = item
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        commandItem?.title = hotKey?.isRegistered == true ? "Команда  \(HotKeyPreset.stored.title)" : "Команда"
        dryRunItem?.state = UserDefaults.standard.bool(forKey: "skydrive.dryRun") ? .on : .off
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
            else { name = "bolt.fill" }
        }
        statusItem?.button?.image = NSImage(systemSymbolName: name, accessibilityDescription: "SkyDrive")
    }

    /// Text fields in the settings window need ⌘V / ⌘C; an accessory app has no menu bar of its own, so this is only for the shortcuts.
    private func setupMainMenu() {
        let main = NSMenu()
        let appItem = NSMenuItem(); main.addItem(appItem)
        let app = NSMenu()
        app.addItem(withTitle: "Настройки…", action: #selector(showSettings), keyEquivalent: ",").target = self
        app.addItem(withTitle: "Выйти", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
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
        let preset = HotKeyPreset.stored
        hotKey = nil
        hotKey = GlobalHotKey(keyCode: preset.keyCode, modifiers: preset.modifiers) { [weak self] in
            Task { @MainActor in self?.togglePill() }
        }
    }

    @objc private func togglePill() {
        if pill.isVisible {
            pill.hide()
            return
        }
        viewModel.capturePreviousFrontApp()
        viewModel.refreshPermissions()
        pill.show()
        viewModel.runtime?.warmUp()         // connection and prompt cache get ready while the user speaks
        // The hotkey flips warm recording on at once.
        viewModel.requestListening()
    }

    @objc private func stopAll() { viewModel.stopExecution() }

    @objc private func toggleDryRun() {
        let on = !UserDefaults.standard.bool(forKey: "skydrive.dryRun")
        Task { await viewModel.runtime?.setDryRun(on) }
        UserDefaults.standard.set(on, forKey: "skydrive.dryRun")
        settingsModel?.dryRun = on
    }

    // MARK: windows

    @objc private func showSettings() {
        if settingsWindow == nil {
            let model = SettingsModel(viewModel: viewModel)
            model.onHotkeyChanged = { [weak self] in self?.applyHotkey() }
            settingsModel = model
            let host = NSHostingController(rootView: SettingsView(model: model))
            let w = NSWindow(contentViewController: host)
            w.title = "Настройки"
            w.styleMask = [.titled, .closable]
            w.isReleasedWhenClosed = false
            w.center()
            settingsWindow = w
        }
        settingsModel?.refresh()
        NSApp.activate(ignoringOtherApps: true)
        settingsWindow?.makeKeyAndOrderFront(nil)
    }

    private func showFirstRun() {
        if let w = firstRunWindow {
            NSApp.activate(ignoringOtherApps: true)
            w.makeKeyAndOrderFront(nil)
            return
        }
        let model = FirstRunModel(viewModel: viewModel)
        firstRunModel = model
        let host = NSHostingController(rootView: FirstRunView(model: model))
        let w = NSWindow(contentViewController: host)
        w.title = "SkyDrive"
        w.styleMask = [.titled, .closable, .fullSizeContentView]
        w.titlebarAppearsTransparent = true
        w.isReleasedWhenClosed = false
        w.center()
        w.delegate = self
        model.onFinish = { [weak w] in w?.close() }
        model.onMicPromptReturned = { [weak self, weak w] in
            guard let self, let w, self.firstRunWindow === w else { return }
            self.viewModel.refreshPermissions()
            self.showFirstRun()
        }
        firstRunWindow = w
        NSApp.activate(ignoringOtherApps: true)
        w.makeKeyAndOrderFront(nil)
    }

    func windowWillClose(_ notification: Notification) {
        guard let window = notification.object as? NSWindow, window === firstRunWindow else { return }
        firstRunModel?.close()
        firstRunModel = nil
        firstRunWindow = nil
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if !FirstRunModel.isDone { showFirstRun() }
        else { pill.show() }
        return true
    }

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

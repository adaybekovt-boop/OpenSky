import AppKit
import SkyDriveCore
import SwiftUI

public enum HotKeyPreset: String, CaseIterable, Identifiable, Sendable {
    case optionSpace, controlSpace, commandShiftSpace, optionShiftSpace
    public var id: String { rawValue }
    public static let defaultsKey = "skydrive.hotkey"
    public static var stored: HotKeyPreset {
        get { HotKeyPreset(rawValue: UserDefaults.standard.string(forKey: defaultsKey) ?? "") ?? .optionSpace }
        set { UserDefaults.standard.set(newValue.rawValue, forKey: defaultsKey) }
    }
    public var title: String {
        switch self {
        case .optionSpace: return "⌥ Пробел"
        case .controlSpace: return "⌃ Пробел"
        case .commandShiftSpace: return "⌘⇧ Пробел"
        case .optionShiftSpace: return "⌥⇧ Пробел"
        }
    }
    /// Carbon key code and modifier mask (kVK_Space = 49; cmdKey 256, shiftKey 512, optionKey 2048, controlKey 4096).
    public var keyCode: UInt32 { 49 }
    public var modifiers: UInt32 {
        switch self {
        case .optionSpace: return 2048
        case .controlSpace: return 4096
        case .commandShiftSpace: return 256 | 512
        case .optionShiftSpace: return 2048 | 512
        }
    }
    public var menuModifiers: NSEvent.ModifierFlags {
        switch self {
        case .optionSpace: return [.option]
        case .controlSpace: return [.control]
        case .commandShiftSpace: return [.command, .shift]
        case .optionShiftSpace: return [.option, .shift]
        }
    }
}

public enum SettingsTab: String, CaseIterable, Identifiable {
    case general, vision, actions, model, routines, profile, privacy, permissions
    public var id: String { rawValue }
    var title: String {
        switch self {
        case .general: return "Основные"
        case .vision: return "Зрение"
        case .actions: return "Действия"
        case .model: return "Модели"
        case .routines: return "Сценарии"
        case .profile: return "Персонализация"
        case .privacy: return "Данные и история"
        case .permissions: return "Разрешения"
        }
    }

    var symbol: String {
        switch self {
        case .general: return "gearshape"
        case .vision: return "eye"
        case .actions: return "cursorarrow.motionlines"
        case .model: return "cpu"
        case .routines: return "square.stack.3d.up"
        case .profile: return "person.crop.circle"
        case .privacy: return "externaldrive"
        case .permissions: return "lock"
        }
    }
}

/// The values behind the settings window. Every change is applied at once; the key only goes to the Keychain.
@MainActor
public final class SettingsModel: ObservableObject {
    public let viewModel: SkyDriveViewModel
    public var onHotkeyChanged: (@MainActor () -> Void)?
    public var onPillModeChanged: (@MainActor () -> Void)?

    @Published public var selectedTab: SettingsTab = .general
    /// The shortcut for the island, and the recorder that changes it.
    @Published public private(set) var hotkeySpec: HotKeySpec = .current
    @Published public private(set) var isRecordingHotkey = false
    @Published public private(set) var hotkeyProblem: String?
    public var hotkeyIsCustom: Bool { HotKeySpec.stored() != nil }
    /// The app lets go of the current shortcut while a new one is recorded (true), and takes it back (false).
    public var onHotkeyRecording: (@MainActor (Bool) -> Void)?
    private var hotkeyMonitor: Any?
    @Published public var autoConfirm: Bool = AutoConfirm.enabled { didSet { AutoConfirm.enabled = autoConfirm } }
    @Published public var pillIdleMode: PillIdleMode { didSet { PillIdleMode.stored = pillIdleMode; onPillModeChanged?() } }
    @Published public var micWarm: MicWarmPolicy {
        didSet {
            UserDefaults.standard.set(micWarm.rawValue, forKey: "skydrive.micWarm")
            if !loading, micWarm != oldValue { viewModel.applyMicWarmPolicy(micWarm) }
        }
    }
    @Published public var cursorSpeed: CursorSpeed { didSet { CursorSpeed.stored = cursorSpeed } }
    /// The same preference the menu item flips; turning it off silences at once.
    @Published public var soundsEnabled: Bool { didSet { if soundsEnabled != oldValue { Sounds.enabled = soundsEnabled } } }
    /// Refused access that costs a feature, and whether Esc Esc can be heard (the first page).
    @Published private(set) var missingAccess: [PermissionKind] = []
    @Published private(set) var escStops = true
    @Published public var visibleInRecordings: Bool { didSet { RecordingVisibility.stored = visibleInRecordings } }
    @Published public var showActions: Bool { didSet { ShowActions.stored = showActions } }
    @Published public var providerEnabled: Bool { didSet { saveModel() } }
    @Published public var modelSpeed: ModelSpeed { didSet { saveModel() } }
    /// The main service, and a second one that takes over on a limit or an outage and gets requests with a screenshot.
    public let primary: ProviderSlotModel
    public let secondary: ProviderSlotModel
    @Published public var secondaryEnabled: Bool { didSet { saveModel() } }
    /// Hold the hotkey to talk, release to run (no waiting for a pause).
    @Published public var pushToTalk: Bool { didSet { UserDefaults.standard.set(pushToTalk, forKey: "skydrive.pushToTalk") } }
    /// Apps and window titles SkyDrive never reads (one per line), on top of the built-in password managers.
    @Published public var shieldText: String {
        didSet {
            guard !loading else { return }
            ShieldList.store(shieldText)
            LiveScreenController.shared.exclusionsChanged()
        }
    }
    /// Opt-in local personalization (city, habitual work apps, content tastes, reply style).
    @Published public var profileEnabled: Bool { didSet { saveProfile() } }
    @Published public var profileCity: String { didSet { saveProfile() } }
    @Published public var profileWorkApps: String { didSet { saveProfile() } }
    @Published public var profileWatchPreference: String { didSet { saveProfile() } }
    @Published public var profileMusicPreference: String { didSet { saveProfile() } }
    @Published public var profileReplyStyle: ReplyStyle { didSet { saveProfile() } }
    private let profileStore = UserProfileStore.shared
    @Published public var showPlans = false
    /// The person's own phrases that run several actions at once.
    @Published public var routines: [UserRoutine] = []
    @Published public private(set) var routinesNote: String?
    private let routineStore = RoutineStore()
    private var loadedRoutines: [UserRoutine] = []

    public func reloadVoiceRoutines() {
        let fresh = routineStore.load()
        guard fresh != loadedRoutines else { return }
        if routines == loadedRoutines {
            routines = fresh
            routinesNote = "Сценарии обновлены"
        } else {
            // Merge nonconflicting edits by id. Keep a local draft of a simultaneous change.
            for item in fresh where !loadedRoutines.contains(item) {
                if let index = routines.firstIndex(where: { $0.id == item.id }) {
                    if !loadedRoutines.contains(routines[index]) {
                        var draft = routines[index]
                        draft.id = UserRoutine().id
                        draft.phrase += " черновик"
                        routines.append(draft)
                    }
                    routines[index] = item
                } else {
                    routines.append(item)
                }
            }
            routinesNote = "Проверь изменения перед сохранением"
        }
        loadedRoutines = fresh
    }
    /// «История очищена»: shown for a moment after the button.
    @Published var confirmClear = false
    @Published public private(set) var historyCleared = false
    @Published public private(set) var plans: [PlanMemory.Summary] = []
    /// The plan whose phrase is being changed, the new words, and what is wrong with them.
    @Published public var editingPlan: String?
    @Published public var planDraft = ""
    @Published public private(set) var planError: String?
    @Published public var dryRun: Bool {
        didSet {
            guard !loading, dryRun != oldValue else { return }
            UserDefaults.standard.set(dryRun, forKey: "skydrive.dryRun")
            let value = dryRun
            Task { await viewModel.runtime?.setDryRun(value, persist: false) }
        }
    }
    @Published public private(set) var permissions: [(kind: PermissionKind, status: PermissionStatus)] = []
    @Published public private(set) var plansCount = 0

    private var loading = true
    private var timer: Timer?

    public init(viewModel: SkyDriveViewModel) {
        self.viewModel = viewModel
        let m = ModelSettings.load()
        pillIdleMode = PillIdleMode.stored
        micWarm = MicWarmPolicy.stored
        cursorSpeed = CursorSpeed.stored
        soundsEnabled = Sounds.enabled
        visibleInRecordings = RecordingVisibility.stored
        showActions = ShowActions.stored
        providerEnabled = m.providerEnabled
        modelSpeed = m.speed
        primary = ProviderSlotModel(slot: m.primary, role: .fast)
        let other: ProviderID = [.gemini, .openAI, .anthropic, .groq].first { $0 != m.providerID } ?? .gemini
        let otherPreset = ProviderCatalog.preset(other)
        secondary = ProviderSlotModel(slot: m.secondary ?? ModelSlot(providerID: other, model: otherPreset.smartModel, baseURL: otherPreset.baseURL), role: .smart)
        secondaryEnabled = m.secondary != nil
        pushToTalk = UserDefaults.standard.bool(forKey: "skydrive.pushToTalk")
        dryRun = UserDefaults.standard.bool(forKey: "skydrive.dryRun")
        let saved = routineStore.load()
        routines = saved
        loadedRoutines = saved
        shieldText = ShieldList.stored()
        let prof = UserProfileStore.shared.load()
        profileEnabled = prof.enabled
        profileCity = prof.homeCity
        profileWorkApps = prof.workApps.joined(separator: ", ")
        profileWatchPreference = prof.watchPreference
        profileMusicPreference = prof.musicPreference
        profileReplyStyle = prof.replyStyle
        loading = false
        primary.onChange = { [weak self] in self?.saveModel() }
        secondary.onChange = { [weak self] in self?.saveModel() }
    }

    // MARK: routines

    /// Installed apps for the picker, by name.
    public var appChoices: [AppEntry] {
        viewModel.apps.sorted { $0.displayName.localizedCaseInsensitiveCompare($1.displayName) == .orderedAscending }
    }

    private var needsRoutineReload = false
    var hasRoutineChanges: Bool { routines != loadedRoutines || needsRoutineReload }

    public func addRoutine() { routines.append(UserRoutine()); routinesNote = nil }

    public func deleteRoutine(_ id: String) { routines.removeAll { $0.id == id }; routinesNote = nil }

    public func addStep(_ kind: RoutineStep.Kind, to routineID: String) {
        guard let i = routines.firstIndex(where: { $0.id == routineID }) else { return }
        let value: String
        switch kind {
        case .openApp: value = ""
        case .openURL: value = "https://"
        case .volume: value = "30"
        case .volumeDelta: value = "-10"
        case .brightness: value = "50"
        case .timer: value = "1500"
        case .theme: value = "dark"
        case .dnd: value = "on"
        }
        routines[i].steps.append(RoutineStep(kind: kind, value: value))
        routinesNote = nil
    }

    /// Saves the list and makes the agent read it. What cannot run is said, and stays unsaved as a command.
    public func saveRoutines() {
        let names = Dictionary(viewModel.apps.map { ($0.bundleID, $0.displayName) }, uniquingKeysWith: { first, _ in first })
        for i in routines.indices {
            for j in routines[i].steps.indices {
                let s = routines[i].steps[j]
                switch s.kind {
                case .openApp: routines[i].steps[j].label = "Открыть " + (names[s.value] ?? "приложение")
                case .openURL: routines[i].steps[j].label = "Открыть " + (URL(string: s.value)?.host ?? "ссылку")
                default: break
                }
            }
        }
        let broken = routines.filter { !RoutineCompiler.problems($0).isEmpty }
        do { try routineStore.save(routines, replacing: loadedRoutines); loadedRoutines = routines } catch { routinesNote = "Не удалось сохранить: \(error.localizedDescription)"; return }
        let applied = viewModel.reloadCommands()
        needsRoutineReload = !applied
        if !broken.isEmpty { routinesNote = "Сохранено, но не заработают: \(broken.count). Подсказка у каждого сценария" }
        else { routinesNote = applied ? "Готово: можно говорить" : "Сохранено. Применится, когда агент закончит: нажмите ещё раз" }
    }

    // MARK: hotkey

    public func startRecordingHotkey() {
        stopRecordingHotkey()
        isRecordingHotkey = true
        hotkeyProblem = nil
        onHotkeyRecording?(true)
        hotkeyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            let code = UInt32(event.keyCode)
            let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
            let taken: Bool = MainActor.assumeIsolated { self?.captured(code: code, flags: flags) ?? false }
            return taken ? nil : event
        }
    }

    public func stopRecordingHotkey() {
        if let m = hotkeyMonitor { NSEvent.removeMonitor(m) }
        hotkeyMonitor = nil
        guard isRecordingHotkey else { return }
        isRecordingHotkey = false
        onHotkeyRecording?(false)
    }

    /// Esc cancels; a shortcut that cannot work says why and the recorder waits for another; a good one is kept.
    private func captured(code: UInt32, flags: NSEvent.ModifierFlags) -> Bool {
        guard isRecordingHotkey else { return false }
        if code == 53, HotKeySpec.carbonModifiers(from: flags) == 0 { stopRecordingHotkey(); return true }
        let spec = HotKeySpec(keyCode: code, modifiers: HotKeySpec.carbonModifiers(from: flags))
        if let problem = spec.problem { hotkeyProblem = problem; return true }
        HotKeySpec.store(spec)
        hotkeySpec = spec
        hotkeyProblem = nil
        stopRecordingHotkey()
        onHotkeyChanged?()
        return true
    }

    /// The shortcut in use changed behind the window's back (a recorded one could not be registered).
    public func syncHotkey() {
        hotkeySpec = .current
        hotkeyProblem = nil
    }

    public func resetHotkey() {
        stopRecordingHotkey()
        HotKeySpec.store(nil)
        hotkeySpec = .current
        hotkeyProblem = nil
        onHotkeyChanged?()
    }

    // MARK: model

    private func current() -> ModelSettings {
        var s = ModelSettings()
        s.providerEnabled = providerEnabled
        s.primary = primary.slot
        s.speed = modelSpeed
        s.secondary = secondaryEnabled ? secondary.slot : nil
        return s
    }

    /// Main and spare change places: each keeps its service, model and key.
    public func swapServices() {
        let first = primary.slot, second = secondary.slot
        primary.apply(second)
        secondary.apply(first)
        saveModel()
    }

    /// The pair that was asked for: Groq answers, Claude Haiku takes over. Keys are still pasted into each (the form says which is missing).
    public func useGroqWithHaiku() {
        let groq = ProviderCatalog.preset(.groq), claude = ProviderCatalog.preset(.anthropic)
        primary.apply(ModelSlot(providerID: .groq, model: ModelSettings.rememberedModel(for: .groq) ?? groq.fastModel, baseURL: groq.baseURL))
        secondary.apply(ModelSlot(providerID: .anthropic, model: claude.fastModel, baseURL: claude.baseURL))
        providerEnabled = true       // each of these saves (a set always runs didSet)
        secondaryEnabled = true
    }

    private func saveModel() {
        guard !loading else { return }
        let s = current()
        s.save()
        viewModel.runtime?.configureModel(settings: s)
    }

    private func saveProfile() {
        guard !loading else { return }
        var p = profileStore.load()
        p.enabled = profileEnabled
        p.homeCity = profileCity.trimmingCharacters(in: .whitespacesAndNewlines)
        p.workApps = profileWorkApps
            .split(whereSeparator: { $0 == "," || $0 == ";" })
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
        p.watchPreference = profileWatchPreference.trimmingCharacters(in: .whitespacesAndNewlines)
        p.musicPreference = profileMusicPreference.trimmingCharacters(in: .whitespacesAndNewlines)
        p.replyStyle = profileReplyStyle
        try? profileStore.save(p)
    }

    // MARK: permissions and memory

    public func refresh(includeKeychain: Bool = true) {
        if includeKeychain {
            primary.refreshKey()
            secondary.refreshKey()
        }
        if selectedTab == .general {
            let missing = [PermissionKind.microphone, .accessibility].filter { PermissionCenter.shared.status($0) == .denied }
            if missing != missingAccess { missingAccess = missing }
            let heard = PermissionCenter.shared.status(.inputMonitoring) == .granted
            if heard != escStops { escStops = heard }
        }
        if selectedTab == .permissions {
            let current = [PermissionKind.microphone, .accessibility, .inputMonitoring, .screenRecording]
                .map { ($0, PermissionCenter.shared.status($0)) }
            if !permissions.elementsEqual(current, by: { $0.0 == $1.0 && $0.1 == $1.1 }) {
                permissions = current
            }
        }
        if selectedTab == .privacy {
            Task {
                let count = await viewModel.runtime?.memory?.count() ?? 0
                if count != plansCount { plansCount = count }
            }
        }
    }

    /// Keep the first page cheap. Only the permission and plan pages need live updates.
    public func startWatching() {
        stopWatching()
        refresh(includeKeychain: selectedTab == .model && providerEnabled)
        guard selectedTab == .permissions || selectedTab == .privacy else { return }
        timer = Timer.scheduledTimer(withTimeInterval: 1.5, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.refresh(includeKeychain: false) }
        }
    }

    public func stopWatching() { timer?.invalidate(); timer = nil; stopRecordingHotkey() }

    public func open(_ kind: PermissionKind) {
        if kind == .microphone, PermissionCenter.shared.status(.microphone) == .notAsked {
            Task { _ = await WarmMicrophone.requestPermission(); refresh(includeKeychain: false) }
            return
        }
        PermissionCenter.shared.openSettings(kind)
    }

    public func forgetPlans() {
        Task { await viewModel.runtime?.memory?.clear(); plansCount = 0; plans = [] }
    }

    /// Commands, remembered plans, logs and the conversation are wiped in one go; settings and keys stay.
    public func clearHistory() {
        LiveScreenController.shared.exclusionsChanged()
        Task {
            await viewModel.runtime?.clearAllHistory()
            viewModel.traces = []
            plansCount = 0
            plans = []
            historyCleared = true
            try? await Task.sleep(for: .seconds(3))
            historyCleared = false
        }
    }

    public func openPlans() {
        showPlans = true
        Task { plans = await viewModel.runtime?.memory?.list() ?? [] }
    }

    public func togglePin(_ plan: PlanMemory.Summary) {
        Task {
            await viewModel.runtime?.memory?.setPinned(phrase: plan.phrase, !plan.pinned)
            plans = await viewModel.runtime?.memory?.list() ?? plans
        }
    }

    public func startEditing(_ plan: PlanMemory.Summary) {
        editingPlan = plan.phrase
        planDraft = plan.phrase
        planError = nil
    }

    public func cancelEditing() { editingPlan = nil; planError = nil }

    public func commitEditing() {
        guard let old = editingPlan else { return }
        Task {
            if await viewModel.runtime?.memory?.rename(phrase: old, to: planDraft) != nil {
                editingPlan = nil
                planError = nil
                plans = await viewModel.runtime?.memory?.list() ?? plans
            } else {
                planError = "Нужно минимум два слова, и не «вставь его»: такая фраза значит разное каждый раз"
            }
        }
    }

    public func forgetPlan(_ plan: PlanMemory.Summary) {
        plans.removeAll { $0.phrase == plan.phrase }
        plansCount = max(0, plansCount - 1)
        Task { await viewModel.runtime?.memory?.forget(phrase: plan.phrase) }
    }
}

public struct SettingsView: View {
    @ObservedObject var model: SettingsModel
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    public static let windowSize = CGSize(width: 860, height: 620)
    /// Behind the content while the window resizes.
    public static var windowBackground: NSColor { SettingsInk.nsColor((0.992, 0.988, 0.980), (0.110, 0.108, 0.104)) }
    public init(model: SettingsModel) { self.model = model }

    public var body: some View {
        HStack(spacing: 0) {
            sidebar
                .frame(width: 196)
                .background(SettingsInk.sidebar)
            SettingsInk.border.frame(width: 1)
            VStack(alignment: .leading, spacing: 0) {
                Text(model.selectedTab.title)
                    .font(.system(size: 22, weight: .semibold))
                    .accessibilityAddTraits(.isHeader)
                    .padding(.top, 41)
                    .padding(.bottom, 20)
                    .padding(.horizontal, 32)
                ScrollView {
                    VStack(alignment: .leading, spacing: 22) {
                        switch model.selectedTab {
                        case .general: generalTab
                        case .vision: VisionSettings(model: model)
                        case .actions: actionsTab
                        case .model: modelTab
                        case .routines: routinesTab
                        case .profile: profileTab
                        case .privacy: privacyTab
                        case .permissions: permissionsTab
                        }
                    }
                    .frame(maxWidth: 640, alignment: .leading)
                    .padding(.horizontal, 32)
                    .padding(.bottom, 32)
                }
                .id(model.selectedTab)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .frame(minWidth: 800, idealWidth: Self.windowSize.width, maxWidth: .infinity,
               minHeight: 510, idealHeight: Self.windowSize.height, maxHeight: .infinity)
        .background(SettingsInk.canvas)
        .ignoresSafeArea(.container, edges: .top)
        .foregroundStyle(SettingsInk.text)
        .tint(SettingsInk.accent)
        .onAppear { model.startWatching() }
        // Back from System Settings: what was missing may be granted now.
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            model.refresh(includeKeychain: false)
        }
        .onChange(of: model.selectedTab) { _, _ in model.startWatching() }
        .onChange(of: model.providerEnabled) { _, enabled in
            if enabled && model.selectedTab == .model { model.refresh() }
        }
        .onDisappear { model.stopWatching() }
        .sheet(isPresented: $model.showPlans) { PlansSheet(model: model) }
        .alert("Очистить историю?", isPresented: $model.confirmClear) {
            Button("Отмена", role: .cancel) {}
            Button("Очистить", role: .destructive, action: model.clearHistory)
        } message: {
            Text("Будут удалены команды, диалог, сохранённые планы и журналы. Сценарии и настройки останутся.")
        }
    }

    private var sidebar: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text("Настройки")
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(SettingsInk.muted)
                .padding(.top, 46)
                .padding(.bottom, 12)
                .padding(.leading, 10)
            ForEach(Array(SettingsTab.allCases.enumerated()), id: \.element) { index, tab in
                if tab == .privacy { Divider().padding(.vertical, 8).padding(.horizontal, 8) }
                SettingsNavigationRow(tab: tab, selected: model.selectedTab == tab) {
                    guard tab != model.selectedTab else { return }
                    withAnimation(reduceMotion ? nil : .easeOut(duration: 0.12)) {
                        model.selectedTab = tab
                    }
                }
                .keyboardShortcut(KeyEquivalent(Character(String(index + 1))), modifiers: .command)
                .help("⌘\(index + 1)")
            }
            Spacer()
            HStack(spacing: 9) {
                Image(nsImage: LogoMark.image)
                    .resizable().interpolation(.high).scaledToFit()
                    .frame(width: 29, height: 29)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 2) {
                    Text("SkyDrive").font(.system(size: 13, weight: .medium))
                    if let version = AppVersion.current {
                        Text(version.description).font(.system(size: 11)).foregroundStyle(SettingsInk.muted)
                    }
                }
            }
            .padding(.horizontal, 10)
            .padding(.bottom, 18)
        }
        .padding(.horizontal, 10)
    }

    @ViewBuilder private var generalTab: some View {
        SettingsAttention(model: model)
        SettingsBlock("Запуск") {
            SettingsLine("Открыть SkyDrive", model.hotkeyProblem ?? "Вызвать или свернуть панель") {
                HStack(spacing: 9) {
                    if model.isRecordingHotkey {
                        Text("Нажмите сочетание…").foregroundStyle(SettingsInk.muted)
                        Button("Отмена", action: model.stopRecordingHotkey)
                    } else {
                        Button(action: model.startRecordingHotkey) { SettingsKey(model.hotkeySpec.display) }
                            .buttonStyle(.plain)
                            .help("Записать другое сочетание")
                        Button("Изменить", action: model.startRecordingHotkey)
                            .buttonStyle(SettingsActionStyle())
                        if model.hotkeyIsCustom {
                            Button(action: model.resetHotkey) { Image(systemName: "arrow.counterclockwise") }
                                .help("Вернуть исходное сочетание")
                                .accessibilityLabel("Сбросить сочетание")
                        }
                    }
                }
            }
            Divider()
            SettingsLine("Панель в покое", model.pillIdleMode == .compact
                         ? "Оставлять маленькую кнопку вверху экрана"
                         : "Скрывать до следующего вызова") {
                Picker("Панель в покое", selection: $model.pillIdleMode) {
                    Text("Компактная").tag(PillIdleMode.compact)
                    Text("Скрытая").tag(PillIdleMode.onDemand)
                }.labelsHidden().frame(width: 143)
            }
        }
        SettingsBlock("Голос и ввод") {
            SettingsSwitch("Говорить при удержании",
                           model.pushToTalk ? "Отпустите клавиши, чтобы выполнить команду" : "После ответа можно сразу продолжить разговор",
                           $model.pushToTalk)
            Divider()
            SettingsLine("Микрофон", model.micWarm == .always
                         ? "Микрофон остаётся активным между вызовами"
                         : "Подключать по запросу и отключать после простоя") {
                Picker("Микрофон", selection: $model.micWarm) {
                    Text("Авто").tag(MicWarmPolicy.auto)
                    Text("Всегда готов").tag(MicWarmPolicy.always)
                }.labelsHidden().frame(width: 143)
            }
        }
        SettingsBlock("Звуки") {
            SettingsLine("Звуки SkyDrive", "Команда принята, готово, нужен ответ, не вышло") {
                HStack(spacing: 10) {
                    Menu("Прослушать") {
                        ForEach(Self.cues, id: \.0) { cue, name in
                            Button(name) { Sounds.director.preview(cue) }
                        }
                    }
                    .fixedSize()
                    .disabled(!model.soundsEnabled)
                    Toggle("Звуки SkyDrive", isOn: $model.soundsEnabled)
                        .toggleStyle(.switch)
                        .labelsHidden()
                }
            }
        }
        SettingsBlock("Быстрые клавиши") {
            SettingsLine("Переключить голос и текст в панели") {
                HStack(spacing: 4) { SettingsKey("⌘"); SettingsKey("D") }
            }
            Divider()
            SettingsLine("Остановить задачу", model.escStops ? nil
                         : "Для Esc Esc нужен «Мониторинг ввода». «Стоп» в островке и меню работает и без него.") {
                HStack(spacing: 4) { SettingsKey("esc"); SettingsKey("esc") }
            }
        }
    }

    private static let cues: [(SoundCue, String)] = [
        (.heard, "Команда принята"), (.done, "Готово"), (.question, "Нужен ответ"), (.error, "Не вышло"),
        (.sticker, "Заметка на экране"), (.callStart, "Начало разговора"), (.callEnd, "Конец разговора"),
    ]

    @ViewBuilder private var actionsTab: some View {
        SettingsBlock("На экране") {
            SettingsLine("Курсор агента", "Показывает цель, не двигая вашу мышь") {
                Picker("Курсор агента", selection: $model.cursorSpeed) {
                    Text("Медленно").tag(CursorSpeed.slow)
                    Text("Обычно").tag(CursorSpeed.normal)
                    Text("Выкл.").tag(CursorSpeed.off)
                }.labelsHidden().frame(width: 135)
            }
            Divider()
            SettingsSwitch("Показывать действия", "Подсвечивать текущий шаг на экране", $model.showActions)
            Divider()
            SettingsSwitch("Видимость на записи", "Включать панель SkyDrive в запись экрана", $model.visibleInRecordings)
        }
        SettingsBlock("Выполнение") {
            SettingsSwitch("Пробный запуск", "Показать план без выполнения действий", $model.dryRun)
            Divider()
            SettingsSwitch("Без подтверждений", "Пропускать запросы согласия там, где это разрешено", $model.autoConfirm)
        }
    }

    private var profileTab: some View {
        SettingsBlock("Личные предпочтения") {
            SettingsSwitch("Использовать профиль", "Хранится на этом Mac. При обращении к модели ей передаются включённые предпочтения.", $model.profileEnabled)
            if model.profileEnabled {
                Divider()
                profileField("Город", "Алматы", $model.profileCity)
                Divider()
                profileField("Рабочие приложения", "Xcode, Telegram", $model.profileWorkApps)
                Divider()
                profileField("Что смотреть", "Научпоп, технологии", $model.profileWatchPreference)
                Divider()
                profileField("Музыка", "Lo-fi, электроника", $model.profileMusicPreference)
                Divider()
                SettingsLine("Стиль ответов") {
                    Picker("Стиль ответов", selection: $model.profileReplyStyle) {
                        ForEach(ReplyStyle.allCases) { Text($0.title).tag($0) }
                    }.labelsHidden().frame(width: 200)
                }
            }
        }
    }

    private func profileField(_ title: String, _ hint: String, _ value: Binding<String>) -> some View {
        SettingsLine(title) {
            TextField(title, text: value, prompt: Text(hint))
                .labelsHidden().textFieldStyle(.roundedBorder).frame(width: 265)
        }
    }

    @ViewBuilder private var privacyTab: some View {
        SettingsBlock("Закрытые окна") {
            VStack(alignment: .leading, spacing: 11) {
                Text("Не читать эти окна").font(.system(size: 13.5, weight: .medium))
                TextEditor(text: $model.shieldText)
                    .font(.system(size: 13)).frame(height: 86)
                    .scrollContentBackground(.hidden).padding(8)
                    .background(SettingsInk.sidebar, in: RoundedRectangle(cornerRadius: 8))
                    .accessibilityLabel("Исключённые окна")
                Text("По одному названию окна или идентификатору приложения в строке. Менеджеры паролей исключены всегда.")
                    .fixedSize(horizontal: false, vertical: true).font(.callout).foregroundStyle(SettingsInk.muted)
            }
            .padding(.vertical, 16)
        }
        SettingsBlock("Память на этом Mac") {
            SettingsLine("Сохранённые планы", "В памяти — \(model.plansCount)") {
                Button("Просмотреть", action: model.openPlans).disabled(model.plansCount == 0)
            }
            Divider()
            SettingsLine("История и журналы", "Команды, диалог и сохранённые планы") {
                Button(model.historyCleared ? "Очищено" : "Очистить…", role: .destructive) { model.confirmClear = true }
                    .disabled(model.historyCleared)
            }
        }
    }

    private var permissionsTab: some View {
        SettingsBlock("Доступ в macOS") {
            ForEach(model.permissions, id: \.kind) { item in
                if item.kind != model.permissions.first?.kind { Divider() }
                SettingsLine(item.kind.title, item.kind.purpose) {
                    if item.status == .granted {
                        Label("Разрешено", systemImage: "checkmark.circle.fill")
                            .font(.system(size: 12.5, weight: .medium))
                            .foregroundStyle(SettingsInk.good)
                    } else {
                        // A refused microphone can only be switched back in System Settings; the rest asks there too.
                        let refused = item.kind == .microphone && item.status == .denied
                        Button(refused ? "Открыть настройки macOS" : "Разрешить…") { model.open(item.kind) }
                            .buttonStyle(SettingsActionStyle(primary: true))
                            .accessibilityLabel("Разрешить — \(item.kind.title)")
                    }
                }
            }
        }
    }

    @ViewBuilder private var modelTab: some View {
        SettingsBlock("Подключение") {
            SettingsSwitch("Внешняя модель", model.providerEnabled
                           ? "Для запросов, которые не удалось выполнить локально"
                           : "Сейчас работают только локальные команды", $model.providerEnabled)
            Divider()
            SettingsLine("Что уходит с Mac", model.providerEnabled
                         ? "Модели: текст команды, недавний диалог, названия приложений, а для вопросов об экране и действий в окнах — текст или снимок активного окна; профиль, если он включён. Голос распознаётся на этом Mac."
                         : "Ваши команды и голос остаются на этом Mac.") { EmptyView() }
            if model.providerEnabled {
                Divider()
                SettingsLine("Режим ответа") {
                    Picker("Режим ответа", selection: $model.modelSpeed) {
                        Text("Быстро").tag(ModelSpeed.fast)
                        Text("Точно").tag(ModelSpeed.accurate)
                    }.pickerStyle(.segmented).labelsHidden().frame(width: 176)
                }
                Divider()
                VStack(alignment: .leading, spacing: 12) {
                    ModelOrder(primary: model.primary, secondary: model.secondary, secondaryEnabled: model.secondaryEnabled)
                    HStack(spacing: 10) {
                        Button("Выбрать Groq и Claude Haiku", action: model.useGroqWithHaiku)
                        if model.secondaryEnabled { Button("Поменять местами", action: model.swapServices) }
                    }
                }.padding(.vertical, 14)
            }
        }
        if model.providerEnabled {
            SettingsBlock("Основная модель") { ProviderForm(slot: model.primary) }
            SettingsBlock("Запасная модель") {
                SettingsSwitch("Включить резерв", "Если основной сервис недоступен или исчерпан лимит", $model.secondaryEnabled)
                if model.secondaryEnabled {
                    Divider()
                    ProviderForm(slot: model.secondary)
                }
            }
        }
    }

    private var routinesTab: some View {
        VStack(alignment: .leading, spacing: 20) {
            SettingsBlock("Своя голосовая команда") {
                VStack(alignment: .leading, spacing: 7) {
                    Text("«Когда я говорю фокус, открой Заметки, сделай звук потише и поставь таймер на 25 минут»")
                        .fixedSize(horizontal: false, vertical: true)
                    Text("Проверьте шаги и скажите «да». Для запуска достаточно слова «фокус».")
                        .foregroundStyle(SettingsInk.muted).font(.callout).fixedSize(horizontal: false, vertical: true)
                }.padding(.vertical, 15)
            }
            let apps = model.appChoices
            ForEach($model.routines) { $routine in
                SettingsBlock(routine.phrase.isEmpty ? "Новый сценарий" : routine.phrase) {
                    VStack(alignment: .leading, spacing: 12) {
                        TextField("Фраза", text: $routine.phrase, prompt: Text("Например, режим работы"))
                            .textFieldStyle(.roundedBorder)
                        ForEach($routine.steps) { $step in
                            RoutineStepRow(step: $step, apps: apps) { routine.steps.removeAll { $0.id == step.id } }
                        }
                        HStack {
                            Menu("Добавить действие") {
                                Button("Открыть приложение") { model.addStep(.openApp, to: routine.id) }
                                Button("Открыть ссылку") { model.addStep(.openURL, to: routine.id) }
                                Button("Таймер") { model.addStep(.timer, to: routine.id) }
                                Button("Яркость") { model.addStep(.brightness, to: routine.id) }
                                Button("Изменить громкость") { model.addStep(.volumeDelta, to: routine.id) }
                                Button("Громкость") { model.addStep(.volume, to: routine.id) }
                                Button("Тема оформления") { model.addStep(.theme, to: routine.id) }
                                Button("Не беспокоить") { model.addStep(.dnd, to: routine.id) }
                            }
                            .controlSize(.small)
                            Spacer()
                            Button("Удалить сценарий", role: .destructive) { model.deleteRoutine(routine.id) }
                                .controlSize(.small)
                        }
                        let problems = RoutineCompiler.problems(routine)
                        if !problems.isEmpty && !(routine.phrase.isEmpty && routine.steps.isEmpty) {
                            Text(problems.joined(separator: ". ")).font(.caption).foregroundStyle(.orange)
                        }
                    }.padding(.vertical, 16)
                }
            }
            HStack(spacing: 10) {
                Button("Новый сценарий") { model.addRoutine() }
                    .buttonStyle(SettingsActionStyle())
                if let note = model.routinesNote {
                    Text(note).font(.callout).foregroundStyle(.secondary).lineLimit(2)
                }
                Spacer(minLength: 0)
                Button("Сохранить") { model.saveRoutines() }
                    .buttonStyle(SettingsActionStyle(primary: true))
                    .disabled(!model.hasRoutineChanges)
                    .keyboardShortcut(.defaultAction)
            }
        }
        .onAppear { model.reloadVoiceRoutines() }
        .onReceive(NotificationCenter.default.publisher(for: RoutineStore.didChange).receive(on: RunLoop.main)) { _ in
            model.reloadVoiceRoutines()
        }
    }
}

/// What the agent remembered: the phrase, what it does, how often it was used. One plan can be forgotten on its own.
struct PlansSheet: View {
    @ObservedObject var model: SettingsModel

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text("Запомненные планы").font(.headline)
                Spacer()
                Button("Забыть всё") { model.forgetPlans() }
                    .controlSize(.small)
                    .disabled(model.plans.isEmpty)
                Button("Готово") { model.showPlans = false }
                    .keyboardShortcut(.defaultAction)
                    .controlSize(.small)
            }
            .padding(.horizontal, 18)
            .padding(.vertical, 12)
            Divider()
            if model.plans.isEmpty {
                Text("Пока ничего")
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                List {
                    ForEach(model.plans) { plan in
                        VStack(alignment: .leading, spacing: 6) {
                            HStack(alignment: .top, spacing: 10) {
                                VStack(alignment: .leading, spacing: 3) {
                                    if model.editingPlan == plan.phrase {
                                        TextField("", text: $model.planDraft)
                                            .textFieldStyle(.roundedBorder)
                                            .onSubmit { model.commitEditing() }
                                    } else {
                                        Text("«\(plan.phrase)»").font(.system(size: 13, weight: .semibold))
                                    }
                                    if !plan.steps.isEmpty {
                                        Text(plan.steps.joined(separator: " → "))
                                            .font(.system(size: 12))
                                            .foregroundStyle(.secondary)
                                            .lineLimit(3)
                                    }
                                    Text("Использовано: \(plan.hits)")
                                        .font(.system(size: 11))
                                        .foregroundStyle(.tertiary)
                                }
                                Spacer(minLength: 8)
                                if model.editingPlan == plan.phrase {
                                    Button("Готово") { model.commitEditing() }.controlSize(.small)
                                    Button("Отмена") { model.cancelEditing() }.controlSize(.small)
                                } else {
                                    Button { model.togglePin(plan) } label: { Image(systemName: plan.pinned ? "pin.fill" : "pin") }
                                        .buttonStyle(.plain)
                                        .foregroundStyle(plan.pinned ? Color.accentColor : Color.secondary)
                                        .help(plan.pinned ? "Закреплён: не вытесняется" : "Закрепить")
                                        .accessibilityLabel(plan.pinned ? "Открепить" : "Закрепить")
                                    Button("Изменить") { model.startEditing(plan) }.controlSize(.small)
                                    Button("Забыть") { model.forgetPlan(plan) }.controlSize(.small)
                                }
                            }
                            if model.editingPlan == plan.phrase, let error = model.planError {
                                Text(error).font(.caption).foregroundStyle(.orange)
                            }
                        }
                        .padding(.vertical, 3)
                    }
                }
            }
        }
        .frame(width: 520, height: 460)
    }
}


/// One action of a routine: what it is, its value, and a way to remove it.
struct RoutineStepRow: View {
    @Binding var step: RoutineStep
    let apps: [AppEntry]
    let onRemove: () -> Void

    private var symbol: String {
        switch step.kind {
        case .openApp: return "app"
        case .openURL: return "link"
        case .volume, .volumeDelta: return "speaker.wave.2"
        case .brightness: return "sun.max"
        case .timer: return "timer"
        case .theme: return "circle.lefthalf.filled"
        case .dnd: return "moon"
        }
    }

    private var volume: Binding<Double> {
        Binding(get: { Double(step.value) ?? 30 }, set: { step.value = String(Int($0)) })
    }

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: symbol).frame(width: 18).foregroundStyle(.secondary)
            switch step.kind {
            case .openApp:
                Picker("", selection: $step.value) {
                    Text("Выберите приложение").tag("")
                    ForEach(apps) { Text($0.displayName).tag($0.bundleID) }
                }
                .labelsHidden()
                Picker("Положение", selection: $step.side) {
                    Text("Открыть").tag(RoutineStep.Side?.none)
                    Text("Слева").tag(Optional(RoutineStep.Side.left))
                    Text("Справа").tag(Optional(RoutineStep.Side.right))
                }
                .labelsHidden().frame(width: 96)
            case .openURL:
                TextField("", text: $step.value, prompt: Text("https://…")).textFieldStyle(.roundedBorder)
            case .timer:
                Text("Таймер")
                TextField("1500", text: $step.value).frame(width: 74).textFieldStyle(.roundedBorder)
                Text("секунд").foregroundStyle(.secondary)
                if let seconds = Int(step.value), (60...86400).contains(seconds) {
                    Text("\(seconds / 60) мин \(seconds % 60) с").monospacedDigit()
                }
            case .volumeDelta:
                Text("Громкость")
                Slider(value: volume, in: -100...100, step: 5)
                Text("\((Int(step.value) ?? 0) > 0 ? "+" : "")\(step.value)%").monospacedDigit().frame(width: 50)
            case .volume, .brightness:
                Slider(value: volume, in: 0...100, step: 5)
                Text("\(step.value)%").monospacedDigit().foregroundStyle(.secondary).frame(width: 44, alignment: .trailing)
            case .theme:
                Picker("", selection: $step.value) {
                    Text("Тёмная").tag("dark")
                    Text("Светлая").tag("light")
                    Text("Переключить").tag("toggle")
                }
                .labelsHidden()
            case .dnd:
                Picker("", selection: $step.value) {
                    Text("Включить «Не беспокоить»").tag("on")
                    Text("Выключить «Не беспокоить»").tag("off")
                }
                .labelsHidden()
            }
            Button(action: onRemove) { Image(systemName: "minus.circle") }
                .buttonStyle(.plain)
                .foregroundStyle(.secondary)
                .accessibilityLabel("Убрать действие")
        }
    }
}

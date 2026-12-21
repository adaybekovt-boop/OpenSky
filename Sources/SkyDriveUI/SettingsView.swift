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
    case general, model, routines, permissions
    public var id: String { rawValue }
    var title: String {
        switch self {
        case .general: return "Основные"
        case .model: return "Модель"
        case .routines: return "Сценарии"
        case .permissions: return "Разрешения"
        }
    }
    var symbol: String {
        switch self {
        case .general: return "slider.horizontal.3"
        case .model: return "sparkles"
        case .routines: return "list.bullet.rectangle"
        case .permissions: return "lock.shield"
        }
    }
    /// The colour of the tile behind the symbol in the sidebar, as in System Settings.
    var tint: Color {
        switch self {
        case .general: return Color(red: 0.45, green: 0.47, blue: 0.52)
        case .model: return Color(red: 0.55, green: 0.36, blue: 0.96)
        case .routines: return Color(red: 1.0, green: 0.58, blue: 0.0)
        case .permissions: return Color(red: 0.20, green: 0.68, blue: 0.35)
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
    @Published public var pillIdleMode: PillIdleMode { didSet { PillIdleMode.stored = pillIdleMode; onPillModeChanged?() } }
    @Published public var micWarm: MicWarmPolicy {
        didSet {
            UserDefaults.standard.set(micWarm.rawValue, forKey: "skydrive.micWarm")
            if !loading, micWarm != oldValue { viewModel.applyMicWarmPolicy(micWarm) }
        }
    }
    @Published public var cursorSpeed: CursorSpeed { didSet { CursorSpeed.stored = cursorSpeed } }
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
    @Published public var shieldText: String { didSet { if !loading { ShieldList.store(shieldText) } } }
    @Published public var showPlans = false
    /// The person's own phrases that run several actions at once.
    @Published public var routines: [UserRoutine] = []
    @Published public private(set) var routinesNote: String?
    private let routineStore = RoutineStore()
    /// «История очищена»: shown for a moment after the button.
    @Published public private(set) var historyCleared = false
    @Published public private(set) var plans: [PlanMemory.Summary] = []
    /// The plan whose phrase is being changed, the new words, and what is wrong with them.
    @Published public var editingPlan: String?
    @Published public var planDraft = ""
    @Published public private(set) var planError: String?
    /// A short spoken answer after a spoken command.
    @Published public var voiceReply: Bool { didSet { UserDefaults.standard.set(voiceReply, forKey: "skydrive.voiceReply") } }
    /// Every question the engine would ask is answered «да» by itself (forbidden actions and password windows stay closed).
    @Published public var autoApprove: Bool {
        didSet {
            guard !loading, autoApprove != oldValue else { return }
            let value = autoApprove
            Task { await viewModel.runtime?.setAutoApprove(value) }
        }
    }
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
        autoApprove = SkyDriveRuntime.autoApproveStored
        voiceReply = UserDefaults.standard.object(forKey: "skydrive.voiceReply") as? Bool ?? true
        routines = routineStore.load()
        shieldText = ShieldList.stored()
        loading = false
        primary.onChange = { [weak self] in self?.saveModel() }
        secondary.onChange = { [weak self] in self?.saveModel() }
        refresh(includeKeychain: true)
    }

    // MARK: routines

    /// Installed apps for the picker, by name.
    public var appChoices: [AppEntry] {
        viewModel.apps.sorted { $0.displayName.localizedCaseInsensitiveCompare($1.displayName) == .orderedAscending }
    }

    public func addRoutine() { routines.append(UserRoutine()); routinesNote = nil }

    public func deleteRoutine(_ id: String) { routines.removeAll { $0.id == id }; routinesNote = nil }

    public func addStep(_ kind: RoutineStep.Kind, to routineID: String) {
        guard let i = routines.firstIndex(where: { $0.id == routineID }) else { return }
        let value: String
        switch kind {
        case .openApp: value = ""
        case .openURL: value = "https://"
        case .volume: value = "30"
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
        do { try routineStore.save(routines) } catch { routinesNote = "Не удалось сохранить: \(error.localizedDescription)"; return }
        let applied = viewModel.reloadCommands()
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

    // MARK: permissions and memory

    public func refresh(includeKeychain: Bool = true) {
        if includeKeychain {
            primary.refreshKey()
            secondary.refreshKey()
        }
        permissions = [PermissionKind.microphone, .accessibility, .inputMonitoring, .screenRecording]
            .map { ($0, PermissionCenter.shared.status($0)) }
        Task { plansCount = await viewModel.runtime?.memory?.count() ?? 0 }
    }

    /// Watches permission toggles while the window is open without polling Keychain every tick.
    public func startWatching() {
        stopWatching()
        refresh(includeKeychain: true)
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

    public init(model: SettingsModel) { self.model = model }

    public var body: some View {
        HStack(spacing: 0) {
            sidebar
            Divider()
            VStack(alignment: .leading, spacing: 0) {
                Text(model.selectedTab.title)
                    .font(.system(size: 20, weight: .semibold))
                    .padding(.horizontal, 24)
                    .padding(.top, 40)
                    .padding(.bottom, 2)
                Group {
                    switch model.selectedTab {
                    case .general: generalTab
                    case .model: modelTab
                    case .routines: routinesTab
                    case .permissions: permissionsTab
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .ignoresSafeArea(.container, edges: .top)
        .frame(width: 780, height: 700)
        .onAppear { model.startWatching() }
        .onDisappear { model.stopWatching() }
        .sheet(isPresented: $model.showPlans) { PlansSheet(model: model) }
    }

    private var sidebar: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 10) {
                Image(nsImage: NSApp.applicationIconImage)
                    .resizable().interpolation(.high)
                    .frame(width: 34, height: 34)
                VStack(alignment: .leading, spacing: 1) {
                    Text("SkyDrive").font(.system(size: 14, weight: .semibold))
                    Text(AppVersion.current?.description ?? "").font(.system(size: 11)).foregroundStyle(.secondary)
                }
            }
            .padding(.horizontal, 10)
            .padding(.top, 44)              // under the window buttons
            .padding(.bottom, 14)
            ForEach(SettingsTab.allCases) { tab in
                SidebarRow(tab: tab, selected: model.selectedTab == tab) { model.selectedTab = tab }
            }
            Spacer()
        }
        .padding(.horizontal, 10)
        .frame(width: 200)
        .background(VisualEffectBackdrop(material: .sidebar).ignoresSafeArea())
    }

    private var generalTab: some View {
        Form {
            Section {
                LabeledContent("Горячая клавиша") {
                    HStack(spacing: 8) {
                        Text(model.isRecordingHotkey ? "Нажмите сочетание…" : model.hotkeySpec.display)
                            .font(.system(size: 13, weight: .medium))
                            .foregroundStyle(model.isRecordingHotkey ? Color.accentColor : Color.primary)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 3)
                            .background(RoundedRectangle(cornerRadius: 7, style: .continuous).fill(Color.primary.opacity(0.08)))
                        Button(model.isRecordingHotkey ? "Отмена" : "Изменить") {
                            if model.isRecordingHotkey { model.stopRecordingHotkey() } else { model.startRecordingHotkey() }
                        }
                        .controlSize(.small)
                        if model.hotkeyIsCustom && !model.isRecordingHotkey {
                            Button("Сбросить") { model.resetHotkey() }.controlSize(.small)
                        }
                    }
                }
                if let problem = model.hotkeyProblem {
                    Text(problem).font(.caption).foregroundStyle(.orange)
                }
                Picker("Островок", selection: $model.pillIdleMode) {
                    ForEach(PillIdleMode.allCases) { Text($0.title).tag($0) }
                }
                Picker("Микрофон", selection: $model.micWarm) {
                    Text("Авто").tag(MicWarmPolicy.auto)
                    Text("Всегда готов").tag(MicWarmPolicy.always)
                }
                Toggle("Говорить, пока держу клавишу", isOn: $model.pushToTalk)
            }
            Section {
                Picker("Курсор", selection: $model.cursorSpeed) {
                    Text("Медленно").tag(CursorSpeed.slow)
                    Text("Обычно").tag(CursorSpeed.normal)
                    Text("Выкл").tag(CursorSpeed.off)
                }
                Text("Указатель SKYNT показывает цель, но не двигает вашу мышь. Если элемент недоступен, потребуется ручное действие.")
                    .font(.caption).foregroundStyle(.secondary)
                Toggle("Показывать действия", isOn: $model.showActions)
                Toggle("Видно на записи экрана", isOn: $model.visibleInRecordings)
                Toggle("Выполнять без подтверждений", isOn: $model.autoApprove)
                Toggle("Отвечать голосом", isOn: $model.voiceReply)
                Toggle("Пробный запуск", isOn: $model.dryRun)
                VStack(alignment: .leading, spacing: 4) {
                    Text("Не читать эти окна")
                    TextEditor(text: $model.shieldText)
                        .font(.system(size: 12.5))
                        .frame(height: 58)
                        .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(Color.primary.opacity(0.12), lineWidth: 0.5))
                    Text("По строке: название окна («Мой банк») или идентификатор приложения. Менеджеры паролей закрыты всегда.")
                        .font(.caption).foregroundStyle(.secondary)
                }
                LabeledContent("История и журналы") {
                    HStack(spacing: 10) {
                        if model.historyCleared { Text("Очищено").foregroundStyle(.secondary) }
                        Button("Очистить всё", action: model.clearHistory)
                            .controlSize(.small)
                            .disabled(model.historyCleared)
                    }
                }
                LabeledContent("Запомненные планы") {
                    HStack(spacing: 10) {
                        Text("\(model.plansCount)")
                            .foregroundStyle(.secondary)
                            .monospacedDigit()
                        Button("Показать…", action: model.openPlans)
                            .controlSize(.small)
                            .disabled(model.plansCount == 0)
                    }
                }
            }
        }
        .formStyle(.grouped)
    }

    private var modelTab: some View {
        Form {
            Section {
                Toggle("Разрешить внешнюю модель", isOn: $model.providerEnabled)
                if !model.providerEnabled { Text("Только локальные команды. Внешние запросы модели выключены.").font(.caption).foregroundStyle(.secondary) }
            }
            if model.providerEnabled {
                Section {
                    ModelOrder(primary: model.primary, secondary: model.secondary, secondaryEnabled: model.secondaryEnabled)
                    HStack(spacing: 10) {
                        Button("Groq основная, Claude Haiku запасная") { model.useGroqWithHaiku() }.controlSize(.small)
                        if model.secondaryEnabled { Button("Поменять местами") { model.swapServices() }.controlSize(.small) }
                    }
                }
                Section("Основная модель") {
                    ProviderForm(slot: model.primary)
                    Picker("Режим", selection: $model.modelSpeed) {
                        Text("Быстро").tag(ModelSpeed.fast)
                        Text("Точно").tag(ModelSpeed.accurate)
                    }
                }
                Section("Запасная модель") {
                    Toggle("Включить запасную", isOn: $model.secondaryEnabled)
                    if model.secondaryEnabled { ProviderForm(slot: model.secondary) }
                }
            }
        }
        .formStyle(.grouped)
    }

    private var routinesTab: some View {
        Form {
            ForEach($model.routines) { $routine in
                Section {
                    TextField("", text: $routine.phrase, prompt: Text("Фраза, например: режим работы"))
                    ForEach($routine.steps) { $step in
                        RoutineStepRow(step: $step, apps: model.appChoices) { routine.steps.removeAll { $0.id == step.id } }
                    }
                    HStack {
                        Menu("Добавить действие") {
                            Button("Открыть приложение") { model.addStep(.openApp, to: routine.id) }
                            Button("Открыть ссылку") { model.addStep(.openURL, to: routine.id) }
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
                }
            }
            Section {
                HStack(spacing: 10) {
                    Button("Новый сценарий") { model.addRoutine() }.controlSize(.small)
                    Button("Сохранить") { model.saveRoutines() }
                        .controlSize(.small)
                        .keyboardShortcut(.defaultAction)
                    if let note = model.routinesNote { Text(note).font(.callout).foregroundStyle(.secondary).lineLimit(2) }
                    Spacer(minLength: 0)
                }
            }
        }
        .formStyle(.grouped)
    }

    private var permissionsTab: some View {
        Form {
            Section {
                ForEach(model.permissions, id: \.kind) { item in
                    LabeledContent {
                        if item.status == .granted {
                            Image(systemName: "checkmark.circle.fill")
                                .font(.system(size: 15))
                                .foregroundStyle(.green)
                        } else {
                            Button("Открыть") { model.open(item.kind) }
                                .controlSize(.small)
                        }
                    } label: {
                        Label(item.kind.title, systemImage: permissionSymbol(item.kind))
                    }
                }
            }
        }
        .formStyle(.grouped)
    }

    private func permissionSymbol(_ kind: PermissionKind) -> String {
        switch kind {
        case .microphone: return "mic"
        case .accessibility: return "accessibility"
        case .inputMonitoring: return "keyboard"
        case .screenRecording: return "rectangle.dashed.badge.record"
        case .automation: return "gearshape.2"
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
        case .volume: return "speaker.wave.2"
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
            case .openURL:
                TextField("", text: $step.value, prompt: Text("https://…")).textFieldStyle(.roundedBorder)
            case .volume:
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


/// One line of the settings sidebar: a coloured tile with the symbol and the name; the chosen one is highlighted.
private struct SidebarRow: View {
    let tab: SettingsTab
    let selected: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 10) {
                Image(systemName: tab.symbol)
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(.white)
                    .frame(width: 24, height: 24)
                    .background(RoundedRectangle(cornerRadius: 6, style: .continuous).fill(tab.tint.gradient))
                Text(tab.title).font(.system(size: 13, weight: selected ? .semibold : .regular))
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 6)
            .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(selected ? Color.accentColor.opacity(0.18) : .clear))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

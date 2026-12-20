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
    case general, model, permissions
    public var id: String { rawValue }
    var title: String {
        switch self {
        case .general: return "Основные"
        case .model: return "Модель"
        case .permissions: return "Разрешения"
        }
    }
    var symbol: String {
        switch self {
        case .general: return "slider.horizontal.3"
        case .model: return "sparkles"
        case .permissions: return "lock.shield"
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
    @Published public var hotkey: HotKeyPreset { didSet { HotKeyPreset.stored = hotkey; onHotkeyChanged?() } }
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
    @Published public var kind: ProviderKind { didSet { if kind != oldValue { kindChanged() } } }
    @Published public var modelName: String { didSet { saveModel() } }
    @Published public var baseURL: String { didSet { saveModel() } }
    @Published public var keyDraft: String = ""
    @Published public private(set) var keySaved: Bool = false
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
        hotkey = HotKeyPreset.stored
        pillIdleMode = PillIdleMode.stored
        micWarm = MicWarmPolicy.stored
        cursorSpeed = CursorSpeed.stored
        visibleInRecordings = RecordingVisibility.stored
        showActions = ShowActions.stored
        providerEnabled = m.providerEnabled
        modelSpeed = m.speed
        kind = m.kind
        modelName = m.model
        baseURL = m.baseURL
        dryRun = UserDefaults.standard.bool(forKey: "skydrive.dryRun")
        loading = false
        refresh(includeKeychain: true)
    }

    // MARK: model

    private func current() -> ModelSettings {
        var s = ModelSettings()
        s.providerEnabled = providerEnabled
        s.kind = kind; s.model = modelName; s.baseURL = baseURL; s.speed = modelSpeed
        return s
    }

    private func saveModel() {
        guard !loading else { return }
        let s = current()
        s.save()
        viewModel.runtime?.configureModel(settings: s)
    }

    private func kindChanged() {
        guard !loading else { return }
        loading = true
        switch kind {
        case .anthropic: modelName = "claude-haiku-5-5"; baseURL = "https://api.anthropic.com"
        case .openAICompatible: modelName = "gpt-5-mini"; baseURL = "https://api.openai.com/v1"
        }
        loading = false
        keySaved = KeychainStore.load(account: current().keyAccount) != nil
        keyDraft = ""
        saveModel()
    }

    public func saveKey() {
        let k = keyDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !k.isEmpty else { return }
        if KeychainStore.save(k, account: current().keyAccount) {
            keyDraft = ""
            keySaved = true
            saveModel()
        }
    }

    public func deleteKey() {
        KeychainStore.delete(account: current().keyAccount)
        keySaved = false
        saveModel()
    }

    // MARK: permissions and memory

    public func refresh(includeKeychain: Bool = true) {
        if includeKeychain {
            keySaved = KeychainStore.load(account: current().keyAccount) != nil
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

    public func stopWatching() { timer?.invalidate(); timer = nil }

    public func open(_ kind: PermissionKind) {
        if kind == .microphone, PermissionCenter.shared.status(.microphone) == .notAsked {
            Task { _ = await WarmMicrophone.requestPermission(); refresh(includeKeychain: false) }
            return
        }
        PermissionCenter.shared.openSettings(kind)
    }

    public func forgetPlans() {
        Task { await viewModel.runtime?.memory?.clear(); plansCount = 0 }
    }
}

public struct SettingsView: View {
    @ObservedObject var model: SettingsModel

    public init(model: SettingsModel) { self.model = model }

    public var body: some View {
        VStack(spacing: 0) {
            Picker("", selection: $model.selectedTab) {
                ForEach(SettingsTab.allCases) { tab in
                    Label(tab.title, systemImage: tab.symbol).tag(tab)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .padding(.horizontal, 20)
            .padding(.top, 14)
            .padding(.bottom, 6)

            Group {
                switch model.selectedTab {
                case .general: generalTab
                case .model: modelTab
                case .permissions: permissionsTab
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .frame(width: 560, height: 728)
        .onAppear { model.startWatching() }
        .onDisappear { model.stopWatching() }
    }

    private var generalTab: some View {
        Form {
            Section {
                Picker("Горячая клавиша", selection: $model.hotkey) {
                    ForEach(HotKeyPreset.allCases) { Text($0.title).tag($0) }
                }
                Picker("Островок", selection: $model.pillIdleMode) {
                    ForEach(PillIdleMode.allCases) { Text($0.title).tag($0) }
                }
                Picker("Микрофон", selection: $model.micWarm) {
                    Text("Авто").tag(MicWarmPolicy.auto)
                    Text("Всегда готов").tag(MicWarmPolicy.always)
                }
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
                Toggle("Пробный запуск", isOn: $model.dryRun)
                LabeledContent("Запомненные планы") {
                    HStack(spacing: 10) {
                        Text("\(model.plansCount)")
                            .foregroundStyle(.secondary)
                            .monospacedDigit()
                        Button("Забыть", action: model.forgetPlans)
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
                Picker("Провайдер", selection: $model.kind) {
                    Text("Anthropic").tag(ProviderKind.anthropic)
                    Text("OpenAI-совместимый").tag(ProviderKind.openAICompatible)
                }
                LabeledContent("Модель") {
                    TextField("", text: $model.modelName)
                        .textFieldStyle(.roundedBorder)
                        .frame(width: 220)
                }
                if model.kind == .openAICompatible {
                    LabeledContent("Адрес") {
                        TextField("", text: $model.baseURL)
                            .textFieldStyle(.roundedBorder)
                            .frame(width: 220)
                    }
                }
                if model.keySaved {
                    LabeledContent("Ключ") {
                        HStack(spacing: 10) {
                            Text("Сохранён").foregroundStyle(.secondary)
                            Button("Удалить", action: model.deleteKey)
                                .controlSize(.small)
                        }
                    }
                } else {
                    LabeledContent("Ключ") {
                        HStack(spacing: 8) {
                            SecureField("", text: $model.keyDraft, prompt: Text("sk-…"))
                                .textFieldStyle(.roundedBorder)
                                .frame(width: 152)
                                .onSubmit { model.saveKey() }
                            Button("Сохранить", action: model.saveKey)
                                .controlSize(.small)
                                .disabled(model.keyDraft.isEmpty)
                        }
                    }
                }
                Picker("Режим", selection: $model.modelSpeed) {
                    Text("Быстро").tag(ModelSpeed.fast)
                    Text("Точно").tag(ModelSpeed.accurate)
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

import AppKit
import SkyDriveCore
import SwiftUI

/// One service in the settings: which, with what key, which model. The key is looked up by its prefix:
/// paste «gsk_…» and Groq is chosen by itself.
@MainActor
public final class ProviderSlotModel: ObservableObject {
    public enum Role { case fast, smart }
    public let role: Role

    @Published public var providerID: ProviderID { didSet { if providerID != oldValue, !loading { providerSwitched() } } }
    @Published public var modelName: String { didSet { if !loading, modelName != oldValue { onChange?() } } }
    @Published public var baseURL: String { didSet { if !loading, baseURL != oldValue { baseChanged() } } }
    @Published public var keyDraft = "" { didSet { if keyDraft != oldValue { keyEdited() } } }
    @Published public private(set) var keySaved = false
    @Published public private(set) var probe: ProviderProbeResult?
    @Published public private(set) var probing = false
    /// Models the service listed on the last check.
    @Published public private(set) var models: [String] = []

    public var onChange: (@MainActor () -> Void)?
    private var loading = true
    private var keepDraft = false
    private var probeTask: Task<Void, Never>?

    public init(slot: ModelSlot, role: Role = .fast) {
        self.role = role
        providerID = slot.providerID
        modelName = slot.model
        baseURL = slot.baseURL
        loading = false
    }

    /// Replaces the whole choice at once (a swap, a ready-made pair). Nothing is saved here: the caller saves once.
    public func apply(_ other: ModelSlot) {
        probeTask?.cancel()
        probing = false
        probe = nil
        models = []
        loading = true
        providerID = other.providerID
        modelName = other.model
        baseURL = other.baseURL
        loading = false
        keyDraft = ""
        refreshKey()
    }

    public var slot: ModelSlot { ModelSlot(providerID: providerID, model: modelName, baseURL: baseURL) }
    public var preset: ProviderPreset { ProviderCatalog.preset(providerID) }
    public var addressEditable: Bool { providerID == .custom || providerID == .local }
    public var asksForKey: Bool { providerID != .local }

    public func refreshKey() { keySaved = KeychainStore.load(account: slot.keyAccount) != nil }

    private func providerSwitched() {
        loading = true
        let p = preset
        modelName = ModelSettings.rememberedModel(for: providerID) ?? (role == .smart ? p.smartModel : p.fastModel)
        if providerID == .custom {
            if baseURL.isEmpty || ProviderCatalog.detect(baseURL: baseURL) != nil { baseURL = "https://" }
        } else {
            baseURL = p.baseURL
        }
        loading = false
        models = []
        probe = nil
        probeTask?.cancel()
        probing = false
        if !keepDraft { keyDraft = "" }
        refreshKey()
        onChange?()
    }

    private func baseChanged() {
        probeTask?.cancel()
        probing = false
        models = []
        probe = nil
        refreshKey()
        onChange?()
    }

    /// A key of a known shape belongs to its service: that service is chosen. A custom server or this Mac is never switched away.
    private func keyEdited() {
        guard let found = ProviderCatalog.detect(key: keyDraft), found != providerID,
              providerID != .custom, providerID != .local else { return }
        keepDraft = true
        providerID = found
        keepDraft = false
    }

    public func saveKey() {
        let k = keyDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !k.isEmpty else { return }
        guard KeychainStore.save(k, account: slot.keyAccount) else {
            probe = ProviderProbeResult(verdict: .other, latencyMs: 0, models: [], message: "Не удалось сохранить ключ в Связке ключей")
            return
        }
        keyDraft = ""
        keySaved = true
        onChange?()
        check()
    }

    public func deleteKey() {
        KeychainStore.delete(account: slot.keyAccount)
        refreshKey()            // what the Keychain says, not what was asked
        probe = nil
        onChange?()
    }

    /// One light request: does the key work, how fast does the service answer, which models it has.
    public func check() {
        probeTask?.cancel()
        let s = slot
        let typed = keyDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        let key = typed.isEmpty ? s.apiKey() : typed
        probing = true
        probe = nil
        probeTask = Task { [weak self] in
            let r = await ProviderProbe.check(provider: s.providerID, baseURL: s.baseURL, apiKey: key)
            // A late answer for an address the person has left is dropped, never shown for the new one.
            guard !Task.isCancelled, let self, self.providerID == s.providerID, self.baseURL == s.baseURL else { return }
            self.probing = false
            self.probe = r
            guard r.isConnected, !r.models.isEmpty else { return }
            self.models = r.models
            if !Set(r.models).contains(self.modelName) {
                let pick = ProviderCatalog.pickModels(for: s.providerID, available: r.models)
                let best = self.role == .smart ? pick.smart : pick.fast
                if Set(r.models).contains(best) { self.modelName = best }
                else if s.providerID == .local || s.providerID == .custom, let first = r.models.first { self.modelName = first }
            }
        }
    }
}

/// The rows for one service: choice, address (for your own server), key, model, check.
struct ProviderForm: View {
    @ObservedObject var slot: ProviderSlotModel

    var body: some View {
        SettingsLine("Сервис") {
            Picker("Сервис", selection: $slot.providerID) {
                ForEach(ProviderID.allCases) { Text(ProviderCatalog.preset($0).title).tag($0) }
            }
            .labelsHidden().frame(width: 240)
        }
        if !slot.preset.badges.isEmpty {
            HStack(spacing: 6) {
                ForEach(slot.preset.badges, id: \.self) { Badge(text: $0) }
            }.padding(.bottom, 12)
        }
        Divider()
        if slot.addressEditable {
            SettingsLine("Адрес") {
                TextField("", text: $slot.baseURL)
                    .textFieldStyle(.roundedBorder)
                    .frame(width: 240)
            }
        }
        if slot.asksForKey {
            SettingsLine("Ключ API") {
                if slot.keySaved {
                    HStack(spacing: 10) {
                        Text("Сохранён").foregroundStyle(.secondary)
                        Button("Удалить") { slot.deleteKey() }.controlSize(.small)
                    }
                } else {
                    HStack(spacing: 8) {
                        SecureField("", text: $slot.keyDraft, prompt: Text(slot.preset.keyHint.isEmpty ? "Ключ API" : slot.preset.keyHint))
                            .textFieldStyle(.roundedBorder)
                            .frame(width: 152)
                            .onSubmit { slot.saveKey() }
                        Button("Сохранить") { slot.saveKey() }
                            .controlSize(.small)
                            .disabled(slot.keyDraft.isEmpty)
                    }
                }
            }
            if !slot.keySaved, let raw = slot.preset.keyURL, let url = URL(string: raw) {
                Link("Получить ключ", destination: url).font(.caption)
            }
        }
        SettingsLine("Модель") {
            if slot.models.count > 1 {
                Picker("", selection: $slot.modelName) {
                    if !slot.models.contains(slot.modelName) { Text(slot.modelName).tag(slot.modelName) }
                    ForEach(slot.models, id: \.self) { Text($0).tag($0) }
                }
                .labelsHidden()
                .frame(width: 240)
            } else {
                TextField("", text: $slot.modelName)
                    .textFieldStyle(.roundedBorder)
                    .frame(width: 240)
            }
        }
        Divider()
        HStack(spacing: 10) {
            Button(slot.probing ? "Проверяю…" : "Проверить") { slot.check() }
                .controlSize(.small)
                .disabled(slot.probing)
            if let r = slot.probe {
                Image(systemName: r.isConnected ? "checkmark.circle.fill" : "exclamationmark.circle.fill")
                    .foregroundStyle(r.isConnected ? Color.green : Color.orange)
                Text(r.message)
                    .font(.callout)
                    .foregroundStyle(r.isConnected ? Color.secondary : Color.orange)
                    .lineLimit(2)
            }
            Spacer(minLength: 0)
        }.padding(.vertical, 14)
    }
}

private struct Badge: View {
    let text: String
    var body: some View {
        Text(text)
            .font(.system(size: 10.5, weight: .medium))
            .padding(.horizontal, 7)
            .padding(.vertical, 2)
            .background(Capsule().fill(SettingsInk.accent.opacity(0.14)))
            .foregroundStyle(SettingsInk.accent)
    }
}


/// «Groq → Claude Haiku»: which service answers first and which takes over, always in step with the two forms above.
struct ModelOrder: View {
    @ObservedObject var primary: ProviderSlotModel
    @ObservedObject var secondary: ProviderSlotModel
    let secondaryEnabled: Bool

    private func name(_ slot: ProviderSlotModel) -> String {
        let title = slot.preset.title
        return slot.modelName.isEmpty ? title : "\(title), \(slot.modelName)"
    }

    var body: some View {
        if secondaryEnabled {
            Text("\(name(primary)) → \(name(secondary)). Запросы со снимками получает модель с поддержкой изображений.")
                .font(.caption).foregroundStyle(.secondary)
        } else {
            Text("Запросы получает \(name(primary)).")
                .font(.caption).foregroundStyle(.secondary)
        }
    }
}

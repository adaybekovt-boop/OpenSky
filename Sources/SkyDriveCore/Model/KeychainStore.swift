import Foundation
import Security

/// API keys live in the macOS Keychain, never in files, defaults or logs.
public enum KeychainStore {
    public static let service = "com.skydrive.app.provider-keys"

    public static func save(_ secret: String, account: String) -> Bool {
        let data = Data(secret.utf8)
        let query: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service, kSecAttrAccount as String: account]
        let updated = SecItemUpdate(query as CFDictionary, [kSecValueData: data] as CFDictionary)
        if updated == errSecSuccess { return true }
        guard updated == errSecItemNotFound else { return false } // keep the old key on failure
        var add = query
        add[kSecValueData as String] = data
        add[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        return SecItemAdd(add as CFDictionary, nil) == errSecSuccess
    }

    public static func load(account: String) -> String? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service, kSecAttrAccount as String: account,
            kSecReturnData as String: true, kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var out: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &out) == errSecSuccess, let d = out as? Data else { return nil }
        return String(data: d, encoding: .utf8)
    }

    @discardableResult
    public static func delete(account: String) -> Bool {
        let query: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service, kSecAttrAccount as String: account]
        let s = SecItemDelete(query as CFDictionary)
        return s == errSecSuccess || s == errSecItemNotFound
    }
}

public enum ProviderKind: String, Codable, Sendable, CaseIterable {
    case anthropic
    case openAICompatible = "openai"
}

/// One service with one model: where to connect and which key to use.
public struct ModelSlot: Sendable, Equatable {
    public var providerID: ProviderID
    public var model: String
    public var baseURL: String

    public init(providerID: ProviderID, model: String, baseURL: String) {
        self.providerID = providerID
        self.model = model
        self.baseURL = baseURL
    }

    /// The Keychain slot is bound to the service and its host: a changed address never gets an old key.
    public var keyAccount: String { ProviderCatalog.keyAccount(provider: providerID, baseURL: baseURL) }

    /// Keychain first; the environment variable is a test convenience and is never stored anywhere.
    public func apiKey() -> String? {
        if let k = KeychainStore.load(account: keyAccount), !k.isEmpty { return k }
        guard ProviderCatalog.mayUseEnvironmentKey(provider: providerID, baseURL: baseURL) else { return nil }
        let env = ProcessInfo.processInfo.environment
        for name in ProviderCatalog.preset(providerID).envVars {
            if let k = env[name], !k.isEmpty { return k }
        }
        return nil
    }

    /// Local servers (Ollama, LM Studio) need no key.
    public var keyIsOptional: Bool {
        if providerID == .anthropic { return false }
        if providerID == .local { return true }
        guard let host = ProviderCatalog.host(of: baseURL) else { return false }
        return ProviderCatalog.isLocalHost(host)
    }

    /// The provider for this slot; nil when a key is needed and there is none.
    public func makeProvider(session: URLSession? = nil) -> (any ModelProvider)? {
        let key = apiKey()
        if key == nil && !keyIsOptional { return nil }
        switch providerID {
        case .anthropic:
            return AnthropicProvider(apiKey: key ?? "", model: model, baseURL: baseURL, session: session)
        default:
            return OpenAICompatibleProvider(apiKey: key, model: model, baseURL: baseURL, providerID: providerID, session: session)
        }
    }
}

/// Which provider and model are used; the key itself is looked up in the Keychain (tests may supply ANTHROPIC_API_KEY).
public struct ModelSettings: Sendable, Equatable {
    public var providerEnabled: Bool = true
    public var providerID: ProviderID = .anthropic
    public var model: String = "claude-haiku-5-5"
    public var baseURL: String = "https://api.anthropic.com"
    public var speed: ModelSpeed = .fast
    /// A second service: takes over when the first is out of limit or down, and gets requests with a screenshot
    /// when the first one cannot see pictures.
    public var secondary: ModelSlot?

    public init() {}

    /// The two kinds of the first versions; kept so older code and tests keep working.
    public var kind: ProviderKind {
        get { providerID == .anthropic ? .anthropic : .openAICompatible }
        set {
            switch newValue {
            case .anthropic: providerID = .anthropic
            case .openAICompatible: if providerID == .anthropic { providerID = .openAI }
            }
        }
    }

    public var primary: ModelSlot {
        get { ModelSlot(providerID: providerID, model: model, baseURL: baseURL) }
        set { providerID = newValue.providerID; model = newValue.model; baseURL = newValue.baseURL }
    }

    static let idKey = "skydrive.provider.id"
    static let kindKey = "skydrive.provider.kind"
    static let modelKey = "skydrive.provider.model"
    static let baseKey = "skydrive.provider.baseURL"
    static let secondIDKey = "skydrive.provider2.id"
    static let secondModelKey = "skydrive.provider2.model"
    static let secondBaseKey = "skydrive.provider2.baseURL"
    static let migratedKey = "skydrive.keys.perHost"

    /// Each provider remembers its own model, so switching back and forth does not lose the choice.
    public static func rememberedModel(for id: ProviderID, in d: UserDefaults = .standard) -> String? {
        let m = d.string(forKey: "skydrive.provider.\(id.rawValue).model")
        return (m?.isEmpty == false) ? m : nil
    }

    public static func remember(model: String, for id: ProviderID, in d: UserDefaults = .standard) {
        d.set(model, forKey: "skydrive.provider.\(id.rawValue).model")
    }

    public static func load() -> ModelSettings {
        var s = ModelSettings()
        let d = UserDefaults.standard
        // New installations start locally; do not consult providers/keys during first launch.
        // Keep the former behavior on upgraded installations until the person opts out.
        s.providerEnabled = (d.object(forKey: "skydrive.provider.enabled") as? Bool)
            ?? d.bool(forKey: "skydrive.firstRunDone")
        let legacyBase = d.string(forKey: baseKey)
        if let raw = d.string(forKey: idKey), let id = ProviderID(rawValue: raw) {
            s.providerID = id
        } else if d.string(forKey: kindKey) == ProviderKind.openAICompatible.rawValue {
            s.providerID = legacyBase.flatMap { ProviderCatalog.detect(baseURL: $0) } ?? (legacyBase == nil ? .openAI : .custom)
        }
        let preset = ProviderCatalog.preset(s.providerID)
        if let m = d.string(forKey: modelKey), !m.isEmpty { s.model = m } else { s.model = preset.fastModel }
        if let b = legacyBase, !b.isEmpty { s.baseURL = b } else { s.baseURL = preset.baseURL }
        s.speed = ModelSpeed.stored
        if let raw = d.string(forKey: secondIDKey), let id = ProviderID(rawValue: raw) {
            let p = ProviderCatalog.preset(id)
            let m = d.string(forKey: secondModelKey) ?? ""
            let b = d.string(forKey: secondBaseKey) ?? ""
            s.secondary = ModelSlot(providerID: id, model: m.isEmpty ? p.smartModel : m, baseURL: b.isEmpty ? p.baseURL : b)
        }
        migrateLegacyKeys(settings: s, defaults: d)
        return s
    }

    public func save() {
        let d = UserDefaults.standard
        d.set(providerEnabled, forKey: "skydrive.provider.enabled")
        d.set(providerID.rawValue, forKey: Self.idKey)
        d.set(kind.rawValue, forKey: Self.kindKey)
        d.set(model, forKey: Self.modelKey)
        d.set(baseURL, forKey: Self.baseKey)
        d.set(speed.rawValue, forKey: "skydrive.modelMode")
        Self.remember(model: model, for: providerID, in: d)
        if let second = secondary {
            d.set(second.providerID.rawValue, forKey: Self.secondIDKey)
            d.set(second.model, forKey: Self.secondModelKey)
            d.set(second.baseURL, forKey: Self.secondBaseKey)
        } else {
            for k in [Self.secondIDKey, Self.secondModelKey, Self.secondBaseKey] { d.removeObject(forKey: k) }
        }
    }

    /// The first versions kept one key per protocol, shared by every address. It moves, once, to the slot of the service
    /// it was used with, and the old slot is emptied: a key never stays reachable from another host.
    static func migrateLegacyKeys(settings s: ModelSettings, defaults d: UserDefaults) {
        guard !d.bool(forKey: migratedKey) else { return }
        defer { d.set(true, forKey: migratedKey) }
        let usedOpenAIKind = d.string(forKey: kindKey) == ProviderKind.openAICompatible.rawValue
        // Anthropic's key belongs to Anthropic whatever is selected now.
        let anthropicSlot = ModelSlot(providerID: .anthropic, model: "", baseURL: ProviderCatalog.preset(.anthropic).baseURL)
        if let k = KeychainStore.load(account: ProviderCatalog.legacyKeyAccount(anthropic: true)), !k.isEmpty {
            if KeychainStore.save(k, account: anthropicSlot.keyAccount) { KeychainStore.delete(account: ProviderCatalog.legacyKeyAccount(anthropic: true)) }
        }
        // The shared OpenAI-style key was used with the address stored then; that is the one in `s` when the old kind was set.
        if let k = KeychainStore.load(account: ProviderCatalog.legacyKeyAccount(anthropic: false)), !k.isEmpty {
            let id: ProviderID = usedOpenAIKind ? s.providerID : (ProviderCatalog.detect(key: k) ?? .openAI)
            let base = usedOpenAIKind ? s.baseURL : ProviderCatalog.preset(id).baseURL
            let slot = ModelSlot(providerID: id == .anthropic ? .openAI : id, model: "", baseURL: base)
            if KeychainStore.save(k, account: slot.keyAccount) { KeychainStore.delete(account: ProviderCatalog.legacyKeyAccount(anthropic: false)) }
        }
    }

    public var keyAccount: String { primary.keyAccount }

    /// Keychain first; the environment variable is a test convenience and is never stored anywhere.
    public func apiKey() -> String? { primary.apiKey() }

    /// Local servers (Ollama, LM Studio) need no key.
    public var keyIsOptional: Bool { primary.keyIsOptional }
}

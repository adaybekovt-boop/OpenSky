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

/// Which provider and model are used; the key itself is looked up in the Keychain (tests may supply ANTHROPIC_API_KEY).
public struct ModelSettings: Sendable, Equatable {
    public var providerEnabled: Bool = true
    public var kind: ProviderKind = .anthropic
    public var model: String = "claude-haiku-5-5"
    public var baseURL: String = "https://api.anthropic.com"
    public var speed: ModelSpeed = .fast

    public init() {}

    static let kindKey = "skydrive.provider.kind"
    static let modelKey = "skydrive.provider.model"
    static let baseKey = "skydrive.provider.baseURL"

    public static func load() -> ModelSettings {
        var s = ModelSettings()
        let d = UserDefaults.standard
        // New installations start locally; do not consult providers/keys during first launch.
        // Keep the former behavior on upgraded installations until the person opts out.
        s.providerEnabled = (d.object(forKey: "skydrive.provider.enabled") as? Bool)
            ?? d.bool(forKey: "skydrive.firstRunDone")
        if let k = d.string(forKey: kindKey), let kind = ProviderKind(rawValue: k) { s.kind = kind }
        if let m = d.string(forKey: modelKey), !m.isEmpty { s.model = m } else if s.kind == .openAICompatible { s.model = "gpt-5-mini" }
        if let b = d.string(forKey: baseKey), !b.isEmpty { s.baseURL = b } else if s.kind == .openAICompatible { s.baseURL = "https://api.openai.com/v1" }
        s.speed = ModelSpeed.stored
        return s
    }

    public func save() {
        let d = UserDefaults.standard
        d.set(providerEnabled, forKey: "skydrive.provider.enabled")
        d.set(kind.rawValue, forKey: Self.kindKey)
        d.set(model, forKey: Self.modelKey)
        d.set(baseURL, forKey: Self.baseKey)
        d.set(speed.rawValue, forKey: "skydrive.modelMode")
    }

    public var keyAccount: String { "provider-\(kind.rawValue)" }

    /// Keychain first; the environment variable is a test convenience and is never stored anywhere.
    public func apiKey() -> String? {
        if let k = KeychainStore.load(account: keyAccount), !k.isEmpty { return k }
        let env = ProcessInfo.processInfo.environment
        let name = kind == .anthropic ? "ANTHROPIC_API_KEY" : "OPENAI_API_KEY"
        if let k = env[name], !k.isEmpty { return k }
        return nil
    }

    /// Local servers (Ollama, LM Studio) need no key.
    public var keyIsOptional: Bool {
        guard kind == .openAICompatible, let host = URL(string: baseURL)?.host else { return false }
        return host == "localhost" || host == "127.0.0.1" || host == "::1" || host.hasSuffix(".local")
    }
}

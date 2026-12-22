import Foundation

/// Every service SkyDrive can talk to. `custom` is any other OpenAI-compatible address.
public enum ProviderID: String, Codable, Sendable, CaseIterable, Identifiable {
    case anthropic
    case openAI = "openai"
    case groq
    case xai
    case gemini
    case nvidia
    case local
    case custom

    public var id: String { rawValue }
}

/// A ready setting for one service: address, default models, what its key looks like, where to get one.
public struct ProviderPreset: Sendable, Equatable {
    public let id: ProviderID
    public let title: String
    public let baseURL: String
    public let fastModel: String
    public let smartModel: String
    /// What a key looks like, for the empty field.
    public let keyHint: String
    /// Where a person gets a key.
    public let keyURL: String?
    public let badges: [String]
    public let needsKey: Bool
    /// Names of environment variables tests and the bench may read a key from (never stored).
    public let envVars: [String]
    /// Regexes over model ids, best first: the first one that matches anything in `/models` picks the fast / smart model.
    let fastPatterns: [String]
    let smartPatterns: [String]
}

public enum ProviderCatalog {
    public static let presets: [ProviderPreset] = [
        ProviderPreset(
            id: .anthropic, title: "Anthropic", baseURL: "https://api.anthropic.com",
            fastModel: "claude-haiku-5-5", smartModel: "claude-sonnet-5-5",
            keyHint: "sk-ant-…", keyURL: "https://console.anthropic.com/settings/keys",
            badges: ["Точнее всего в действиях"], needsKey: true, envVars: ["ANTHROPIC_API_KEY"],
            fastPatterns: ["^claude-haiku-[\\d-]+$"], smartPatterns: ["^claude-sonnet-[\\d-]+$", "^claude-opus-[\\d-]+$"]),
        ProviderPreset(
            id: .openAI, title: "OpenAI", baseURL: "https://api.openai.com/v1",
            fastModel: "gpt-5-mini", smartModel: "gpt-5",
            keyHint: "sk-proj-…", keyURL: "https://platform.openai.com/api-keys",
            badges: ["Vision"], needsKey: true, envVars: ["OPENAI_API_KEY"],
            fastPatterns: ["^gpt-[\\d.]+-mini$", "^gpt-4o-mini$"], smartPatterns: ["^gpt-[\\d.]+$", "^gpt-4o$"]),
        ProviderPreset(
            id: .groq, title: "Groq", baseURL: "https://api.groq.com/openai/v1",
            // Fast: a model that writes several tool calls in one answer (the prompt asks for that). Groq's own table says
            // gpt-oss does not do parallel tool calls and does not list Llama 4 Scout for tool use; Llama 3.3 70B does both.
            fastModel: "llama-3.3-70b-versatile", smartModel: "openai/gpt-oss-120b",
            keyHint: "gsk_…", keyURL: "https://console.groq.com/keys",
            badges: ["Максимальная скорость", "Бесплатный тариф"], needsKey: true, envVars: ["GROQ_API_KEY"],
            fastPatterns: ["llama-3\\.3-70b", "llama-4-scout", "gpt-oss-20b"], smartPatterns: ["gpt-oss-120b", "llama-3\\.3-70b", "llama-4-maverick"]),
        ProviderPreset(
            id: .xai, title: "xAI Grok (SpaceXSI)", baseURL: "https://api.x.ai/v1",
            fastModel: "grok-4.7", smartModel: "grok-4.7",
            keyHint: "xai-…", keyURL: "https://console.x.ai",
            badges: ["Vision"], needsKey: true, envVars: ["XAI_API_KEY"],
            fastPatterns: ["^grok-[\\d.]+-fast(-non-reasoning)?$", "^grok-[\\d.]+-mini$", "^grok-[\\d.]+$"], smartPatterns: ["^grok-[\\d.]+$"]),
        ProviderPreset(
            id: .gemini, title: "Google Gemini", baseURL: "https://generativelanguage.googleapis.com/v1beta/openai",
            fastModel: "gemini-3.5-flash", smartModel: "gemini-3.5-pro",
            keyHint: "AIzaSy…", keyURL: "https://aistudio.google.com/apikey",
            badges: ["Лучший Vision", "Бесплатный тариф"], needsKey: true, envVars: ["GEMINI_API_KEY", "GOOGLE_API_KEY"],
            fastPatterns: ["^gemini-[\\d.]+-flash$"], smartPatterns: ["^gemini-[\\d.]+-pro$", "^gemini-[\\d.]+-flash$"]),
        ProviderPreset(
            id: .nvidia, title: "NVIDIA Build", baseURL: "https://integrate.api.nvidia.com/v1",
            fastModel: "meta/llama-3.3-70b-instruct", smartModel: "meta/llama-3.3-70b-instruct",
            keyHint: "nvapi-…", keyURL: "https://build.nvidia.com/settings/api-keys",
            badges: ["Бесплатные кредиты"], needsKey: true, envVars: ["NVIDIA_API_KEY"],
            fastPatterns: ["^meta/llama-3\\.3-70b-instruct$", "nemotron.*(nano|bolt)"], smartPatterns: ["^moonshotai/kimi-k[\\d.]+", "nemotron.*(super|ultra)", "^meta/llama-3\\.3-70b-instruct$"]),
        ProviderPreset(
            id: .local, title: "На этом Mac (Ollama, LM Studio)", baseURL: "http://127.0.0.1:11434/v1",
            fastModel: "llama3.2", smartModel: "llama3.2",
            keyHint: "", keyURL: nil,
            badges: ["Без интернета", "Приватно"], needsKey: false, envVars: [],
            fastPatterns: [], smartPatterns: []),
        ProviderPreset(
            id: .custom, title: "Свой сервер", baseURL: "https://",
            fastModel: "", smartModel: "",
            keyHint: "", keyURL: nil,
            badges: [], needsKey: false, envVars: ["OPENAI_API_KEY"],
            fastPatterns: [], smartPatterns: []),
    ]

    public static func preset(_ id: ProviderID) -> ProviderPreset {
        presets.first { $0.id == id } ?? presets[1]
    }

    // MARK: recognising a provider

    /// The service a pasted key belongs to, by its prefix. nil when it is not one of the known shapes.
    public static func detect(key raw: String) -> ProviderID? {
        let k = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if k.hasPrefix("sk-ant-") { return .anthropic }
        if k.hasPrefix("gsk_") { return .groq }
        if k.hasPrefix("nvapi-") { return .nvidia }
        if k.hasPrefix("xai-") { return .xai }
        if k.hasPrefix("AIza") { return .gemini }
        if k.hasPrefix("sk-") { return .openAI }
        return nil
    }

    /// The preset an address belongs to (so an old custom setting finds its place). nil for an unknown host.
    public static func detect(baseURL: String) -> ProviderID? {
        guard let host = host(of: baseURL) else { return nil }
        if isLocalHost(host) { return .local }
        for p in presets where p.id != .local && p.id != .custom {
            if let h = Self.host(of: p.baseURL), h == host { return p.id }
        }
        return nil
    }

    public static func host(of baseURL: String) -> String? {
        guard let h = URL(string: baseURL.trimmingCharacters(in: .whitespacesAndNewlines))?.host?.lowercased(), !h.isEmpty else { return nil }
        return h
    }

    /// This Mac only: loopback. A name on the local network («mini.local») is another computer, and plain http to it
    /// would carry the key across the network.
    public static func isLocalHost(_ host: String) -> Bool {
        if host == "localhost" || host == "::1" || host == "[::1]" { return true }
        // A DNS name can also start with "127.". Accept only four decimal octets.
        let parts = host.split(separator: ".", omittingEmptySubsequences: false)
        return parts.count == 4 && parts.first == "127" && parts.dropFirst().allSatisfy { part in
            guard let octet = UInt8(part) else { return false }
            return String(octet) == part
        }
    }

    // MARK: addresses

    public enum AddressCheck: Sendable, Equatable {
        case ok(URL)
        case invalid
        /// Plain http outside this Mac: the key would travel unprotected.
        case insecure
    }

    /// Cloud addresses must be https; plain http is for this Mac only.
    public static func validate(baseURL raw: String) -> AddressCheck {
        let t = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URL(string: t), url.user == nil, url.password == nil,
              let scheme = url.scheme?.lowercased(), let host = url.host?.lowercased(), !host.isEmpty else { return .invalid }
        if scheme == "https" { return .ok(url) }
        if scheme == "http" { return isLocalHost(host) ? .ok(url) : .insecure }
        return .invalid
    }

    // MARK: keys

    /// A key from the environment (a test convenience) belongs to the service's own address: with another address typed in,
    /// it must not be sent there.
    public static func mayUseEnvironmentKey(provider: ProviderID, baseURL: String) -> Bool {
        guard provider != .custom, provider != .local else { return false }
        guard let mine = host(of: baseURL), let official = host(of: preset(provider).baseURL) else { return false }
        return mine == official
    }

    /// One Keychain slot per (service, host): changing the address never sends an old key to a new server.
    public static func keyAccount(provider: ProviderID, baseURL: String) -> String {
        let host = host(of: baseURL) ?? host(of: preset(provider).baseURL) ?? "unknown"
        return "provider.\(provider.rawValue).\(host)"
    }

    /// Slots of the first versions: one per protocol, shared by every address.
    public static func legacyKeyAccount(anthropic: Bool) -> String { anthropic ? "provider-anthropic" : "provider-openai" }

    // MARK: what the service takes

    public static func capabilities(for provider: ProviderID, model: String) -> ProviderCapabilities {
        var c = ProviderCapabilities()
        let m = model.lowercased()
        switch provider {
        case .anthropic:
            c.maxContextTokens = 200_000
        case .openAI:
            c.streamsUsage = true
            c.supportsReasoningEffort = m.hasPrefix("gpt-5") || m.hasPrefix("o1") || m.hasPrefix("o3") || m.hasPrefix("o4")
            c.maxContextTokens = 400_000
        case .groq:
            c.streamsUsage = true
            c.supportsToolChoiceRequired = false
            c.supportsVision = m.contains("llama-4") || m.contains("vision")
            c.stripsReasoningTags = true
            c.slicesPrompt = true
            c.maxContextTokens = 128_000
        case .xai:
            c.streamsUsage = true
            c.supportsVision = m.hasPrefix("grok-4") || m.contains("vision")
            c.maxContextTokens = 256_000
        case .gemini:
            c.streamsUsage = true
            c.allowsAdditionalProperties = false
            c.maxContextTokens = 1_000_000
        case .nvidia:
            c.supportsToolChoiceRequired = false
            c.supportsVision = m.contains("vision") || m.contains("-vl") || m.contains("vl-")
            c.stripsReasoningTags = true
            c.slicesPrompt = true
        case .local:
            c.supportsToolChoiceRequired = false
            c.supportsVision = m.contains("llava") || m.contains("vision") || m.contains("-vl") || m.contains("gemma3")
            c.stripsReasoningTags = true
            c.slicesPrompt = true
            c.maxContextTokens = 32_000
        case .custom:
            c.supportsReasoningEffort = m.hasPrefix("gpt-5") || m.hasPrefix("o1") || m.hasPrefix("o3") || m.hasPrefix("o4")
        }
        return c
    }

    // MARK: choosing models from a live list

    /// Ids that are not chat models and never fit the agent.
    private static let noise = ["embed", "tts", "whisper", "audio", "image", "imagine", "video", "moderation", "guard", "transcribe", "rerank", "realtime", "dall", "veo", "lyria", "robotics", "live", "computer-use", "search", "-vl-embed"]

    /// «models/gemini-3.8-flash» → «gemini-3.8-flash».
    public static func cleanModelID(_ id: String) -> String { id.hasPrefix("models/") ? String(id.dropFirst(7)) : id }

    /// The best fast and smart model among `available` (ids as the service lists them), falling back to the preset's defaults.
    public static func pickModels(for provider: ProviderID, available: [String]) -> (fast: String, smart: String) {
        let p = preset(provider)
        let ids = available.map(cleanModelID).filter { id in !noise.contains { id.lowercased().contains($0) } }
        func pick(_ patterns: [String], fallback: String) -> String {
            for pattern in patterns {
                guard let re = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else { continue }
                let hits = ids.filter { re.firstMatch(in: $0, range: NSRange($0.startIndex..., in: $0)) != nil }
                if let best = hits.max(by: { versionLess($0, $1) }) { return best }
            }
            if !fallback.isEmpty, ids.contains(fallback) { return fallback }
            return fallback.isEmpty ? (ids.first ?? "") : fallback
        }
        let fast = pick(p.fastPatterns, fallback: p.fastModel)
        let smart = pick(p.smartPatterns, fallback: p.smartModel)
        return (fast, smart)
    }

    /// «gemini-3.8-flash» is newer than «gemini-3.6-flash», and «gpt-5» than «gpt-4o»: compare the numbers inside the ids.
    static func versionLess(_ a: String, _ b: String) -> Bool {
        let na = numbers(in: a), nb = numbers(in: b)
        for i in 0..<min(na.count, nb.count) where na[i] != nb[i] { return na[i] < nb[i] }
        if na.count != nb.count { return na.count < nb.count }
        return a.count > b.count        // the shorter id is the plain, non-preview one
    }

    private static func numbers(in s: String) -> [Int] {
        var out: [Int] = []
        var cur = ""
        for ch in s {
            if ch.isNumber, ch.isASCII { cur.append(ch) } else if !cur.isEmpty { out.append(Int(cur) ?? 0); cur = "" }
        }
        if !cur.isEmpty { out.append(Int(cur) ?? 0) }
        return out
    }
}

import Foundation

// MARK: - JSON

public enum JSONValue: Sendable, Equatable, Codable {
    case null
    case bool(Bool)
    case number(Double)
    case string(String)
    case array([JSONValue])
    case object([String: JSONValue])

    public init(from decoder: Decoder) throws {
        let c = try decoder.singleValueContainer()
        if c.decodeNil() { self = .null }
        else if let b = try? c.decode(Bool.self) { self = .bool(b) }
        else if let n = try? c.decode(Double.self) { self = .number(n) }
        else if let s = try? c.decode(String.self) { self = .string(s) }
        else if let a = try? c.decode([JSONValue].self) { self = .array(a) }
        else { self = .object(try c.decode([String: JSONValue].self)) }
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.singleValueContainer()
        switch self {
        case .null: try c.encodeNil()
        case .bool(let b): try c.encode(b)
        case .number(let n): try c.encode(n)
        case .string(let s): try c.encode(s)
        case .array(let a): try c.encode(a)
        case .object(let o): try c.encode(o)
        }
    }

    public var string: String? {
        switch self {
        case .string(let s): return s
        case .number(let n): return n == n.rounded() && abs(n) < 1e15 ? String(Int(n)) : String(n)
        case .bool(let b): return b ? "true" : "false"
        default: return nil
        }
    }
    public var object: [String: JSONValue]? { if case .object(let o) = self { return o } else { return nil } }

    public static func parse(_ text: String) -> JSONValue? {
        guard let d = text.data(using: .utf8), let v = try? JSONDecoder().decode(JSONValue.self, from: d) else { return nil }
        return v
    }

    /// Arguments as plain strings: what the engine's ops take.
    public var stringArguments: [String: String] {
        var out: [String: String] = [:]
        for (k, v) in object ?? [:] {
            if let s = v.string { out[k] = s }
            else if case .object(let inner) = v { for (k2, v2) in inner { if let s = v2.string { out["\(k).\(k2)"] = s } } }
        }
        return out
    }
}

// MARK: - requests and events

public enum ModelSpeed: String, Codable, Sendable, CaseIterable {
    case fast
    case accurate

    public static var stored: ModelSpeed {
        ModelSpeed(rawValue: UserDefaults.standard.string(forKey: "skydrive.modelMode") ?? "") ?? .fast
    }
}

public struct ToolSpec: Sendable, Equatable {
    public let name: String
    public let description: String
    /// JSON Schema of the arguments (type: object).
    public let schema: JSONValue
    public init(name: String, description: String, schema: JSONValue) {
        self.name = name
        self.description = description
        self.schema = schema
    }
}

public struct ToolCall: Sendable, Equatable {
    public let id: String
    public let name: String
    public let input: JSONValue
    public init(id: String, name: String, input: JSONValue) {
        self.id = id
        self.name = name
        self.input = input
    }
}

public enum ModelBlock: Sendable, Equatable {
    case text(String)
    case toolUse(ToolCall)
    case toolResult(id: String, content: String, isError: Bool)
    /// A reduced screenshot (tier 5). Never cached or stored; it only travels with the request that needs it.
    case image(mediaType: String, base64: String)
    /// Provider-specific block that must be sent back unchanged (Anthropic thinking blocks with their signature).
    case opaque(JSONValue)
}

public struct ModelMessage: Sendable, Equatable {
    public enum Role: String, Sendable { case user, assistant }
    public let role: Role
    public let blocks: [ModelBlock]
    public init(role: Role, blocks: [ModelBlock]) {
        self.role = role
        self.blocks = blocks
    }
    public static func user(_ text: String) -> ModelMessage { ModelMessage(role: .user, blocks: [.text(text)]) }
}

public struct ModelRequest: Sendable {
    /// Stable prefix (instructions, tools, app and command catalogue): the part providers cache.
    public var system: String
    public var tools: [ToolSpec]
    public var messages: [ModelMessage]
    public var speed: ModelSpeed
    public var maxTokens: Int
    public init(system: String, tools: [ToolSpec], messages: [ModelMessage], speed: ModelSpeed, maxTokens: Int = 2048) {
        self.system = system
        self.tools = tools
        self.messages = messages
        self.speed = speed
        self.maxTokens = maxTokens
    }
}

public struct ModelUsage: Sendable, Equatable {
    public var inputTokens = 0
    public var outputTokens = 0
    public var cacheReadTokens = 0
    public var cacheWriteTokens = 0
    public init() {}
}

public enum ModelStop: String, Sendable, Equatable {
    case endTurn = "end_turn"
    case toolUse = "tool_use"
    case maxTokens = "max_tokens"
    case refusal
    case other
}

public enum ModelEvent: Sendable, Equatable {
    case textDelta(String)
    /// One finished tool call: it is emitted the moment its block closes, not when the whole answer ends.
    case toolCall(ToolCall)
    case opaque(JSONValue)
    case finished(ModelStop, ModelUsage)
}

public enum ModelError: Error, LocalizedError, Sendable, Equatable {
    case noKey
    case http(status: Int, message: String)
    case refused(String)
    case malformed(String)
    case transport(String)

    public var errorDescription: String? {
        switch self {
        case .noKey: return "Нет ключа модели"
        case .http(let s, let m): return "Модель ответила \(s): \(m)"
        case .refused(let c): return "Модель отказалась выполнять запрос (\(c))"
        case .malformed(let m): return "Непонятный ответ модели: \(m)"
        case .transport(let m): return "Нет связи с моделью: \(m)"
        }
    }
}

public protocol ModelProvider: Sendable {
    var name: String { get }
    var modelID: String { get }
    func stream(_ request: ModelRequest) -> AsyncThrowingStream<ModelEvent, Error>
    /// Opens the connection and fills the provider's prompt cache; failures are silent.
    func warmUp(system: String, tools: [ToolSpec], speed: ModelSpeed) async
    var capabilities: ProviderCapabilities { get }
}

public extension ModelProvider {
    var capabilities: ProviderCapabilities { .default }
}

// MARK: - secrets never reach logs

public enum Secrets {
    /// Replaces every known secret and every key-shaped token in `text`.
    public static func redact(_ text: String, secrets: [String] = []) -> String {
        var out = text
        for s in secrets where s.count >= 8 { out = out.replacingOccurrences(of: s, with: "«ключ»") }
        // sk-ant-…, sk-…, Bearer …
        let patterns = ["sk-ant-[A-Za-z0-9_\\-]{8,}", "sk-[A-Za-z0-9_\\-]{16,}", "Bearer\\s+[A-Za-z0-9._\\-]{12,}"]
        for p in patterns {
            if let re = try? NSRegularExpression(pattern: p) {
                out = re.stringByReplacingMatches(in: out, range: NSRange(out.startIndex..., in: out), withTemplate: "«ключ»")
            }
        }
        return out
    }
}

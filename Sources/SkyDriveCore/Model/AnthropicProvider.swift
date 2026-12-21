import Foundation

// MARK: - request body

enum AnthropicWire {
    static let version = "2023-06-01"

    static func toolJSON(_ t: ToolSpec) -> JSONValue {
        .object([
            "name": .string(t.name), "description": .string(t.description),
            "input_schema": t.schema, "eager_input_streaming": .bool(true),
        ])
    }

    static func blockJSON(_ b: ModelBlock) -> JSONValue {
        switch b {
        case .text(let s): return .object(["type": .string("text"), "text": .string(s)])
        case .toolUse(let c): return .object(["type": .string("tool_use"), "id": .string(c.id), "name": .string(c.name), "input": c.input])
        case .toolResult(let id, let content, let isError):
            var o: [String: JSONValue] = ["type": .string("tool_result"), "tool_use_id": .string(id), "content": .string(content)]
            if isError { o["is_error"] = .bool(true) }
            return .object(o)
        case .image(let mediaType, let base64):
            return .object(["type": .string("image"), "source": .object(["type": .string("base64"), "media_type": .string(mediaType), "data": .string(base64)])])
        case .opaque(let v): return v
        }
    }

    /// `cache_control` sits on the system block, which caches everything before it (tools, then system).
    /// Fast: low effort, thinking off, a tool call is forced (a spoken answer is the `reply` tool).
    /// Accurate: adaptive thinking, medium effort, the model may think before it calls.
    /// Models that answer 400 to `thinking: disabled` (Sonnet 5 and later think adaptively and cannot be told not to).
    static func rejectsDisabledThinking(_ model: String) -> Bool { model.lowercased().hasPrefix("claude-sonnet-5") }

    /// A 400 that is about `thinking` or `tool_choice`: worth one retry without the field.
    static func isThinkingRejection(status: Int, body: String) -> Bool {
        guard status == 400 else { return false }
        let b = body.lowercased()
        return b.contains("thinking") || b.contains("tool_choice") || b.contains("tool choice")
    }

    /// `omitThinking`: the model does not take «disabled»; the field is left out and the tool call is no longer forced
    /// (a forced tool does not go together with thinking), so a spoken answer arrives as text and is shown as a reply.
    static func body(_ r: ModelRequest, model: String, stream: Bool, warm: Bool = false, omitThinking: Bool = false) -> JSONValue {
        var o: [String: JSONValue] = [
            "model": .string(model),
            "max_tokens": .number(Double(warm ? 0 : r.maxTokens)),
            "system": .array([.object(["type": .string("text"), "text": .string(r.system), "cache_control": .object(["type": .string("ephemeral")])])]),
            "tools": .array(r.tools.map(toolJSON)),
            "messages": .array(r.messages.map { m in
                .object(["role": .string(m.role.rawValue), "content": .array(m.blocks.map(blockJSON))])
            }),
        ]
        if stream { o["stream"] = .bool(true) }
        switch r.speed {
        case .fast:
            if !omitThinking { o["thinking"] = .object(["type": .string("disabled")]) }
            o["output_config"] = .object(["effort": .string("low")])
            if !warm { o["tool_choice"] = .object(["type": .string(omitThinking ? "auto" : "any")]) }
        case .accurate:
            o["thinking"] = .object(["type": .string("adaptive")])
            o["output_config"] = .object(["effort": .string("medium")])
            if !warm { o["tool_choice"] = .object(["type": .string("auto")]) }
        }
        return .object(o)
    }
}

// MARK: - stream decoder

/// Turns Anthropic SSE `data:` payloads into model events. A tool call is emitted when its block closes.
final class AnthropicStreamDecoder {
    private struct Block {
        var type: String
        var id = ""
        var name = ""
        var json = ""
        var thinking = ""
        var signature = ""
        var data = ""
        var replySent = 0
    }
    private var blocks: [Int: Block] = [:]
    private let streamsReply: Bool

    init(streamsReply: Bool = false) { self.streamsReply = streamsReply }
    private var usage = ModelUsage()
    private var stop: ModelStop = .other
    private(set) var finished = false

    func feed(_ payload: String) throws -> [ModelEvent] {
        guard let v = JSONValue.parse(payload), let o = v.object, let type = o["type"]?.string else { return [] }
        switch type {
        case "message_start":
            if let u = o["message"]?.object?["usage"]?.object { readUsage(u) }
            return []
        case "content_block_start":
            guard let idx = Int(o["index"]?.string ?? ""), let cb = o["content_block"]?.object else { return [] }
            var b = Block(type: cb["type"]?.string ?? "")
            b.id = cb["id"]?.string ?? ""
            b.name = cb["name"]?.string ?? ""
            b.data = cb["data"]?.string ?? ""
            blocks[idx] = b
            return []
        case "content_block_delta":
            guard let idx = Int(o["index"]?.string ?? ""), let d = o["delta"]?.object, var b = blocks[idx] else { return [] }
            var out: [ModelEvent] = []
            switch d["type"]?.string {
            case "text_delta": if let t = d["text"]?.string, !t.isEmpty { out.append(.textDelta(t)) }
            case "input_json_delta":
                b.json += d["partial_json"]?.string ?? ""
                if streamsReply, b.name == "reply", let text = PartialJSON.stringValue(forKey: "text", in: b.json) {
                    let (part, total) = PartialJSON.newPart(of: text, afterScalars: b.replySent)
                    if !part.isEmpty { out.append(.replyDelta(part)); b.replySent = total }
                }
            case "thinking_delta": b.thinking += d["thinking"]?.string ?? ""
            case "signature_delta": b.signature += d["signature"]?.string ?? ""
            default: break
            }
            blocks[idx] = b
            return out
        case "content_block_stop":
            guard let idx = Int(o["index"]?.string ?? ""), let b = blocks.removeValue(forKey: idx) else { return [] }
            switch b.type {
            case "tool_use":
                let text = b.json.trimmingCharacters(in: .whitespacesAndNewlines)
                let input = text.isEmpty ? JSONValue.object([:]) : JSONValue.parse(text)
                guard let input, input.object != nil else {
                    throw ModelError.malformed("аргументы инструмента \(b.name) обрезаны или не JSON")
                }
                return [.toolCall(ToolCall(id: b.id, name: b.name, input: input))]
            case "thinking":
                return [.opaque(.object(["type": .string("thinking"), "thinking": .string(b.thinking), "signature": .string(b.signature)]))]
            case "redacted_thinking":
                return [.opaque(.object(["type": .string("redacted_thinking"), "data": .string(b.data)]))]
            default:
                return []
            }
        case "message_delta":
            if let d = o["delta"]?.object, let r = d["stop_reason"]?.string { stop = ModelStop(rawValue: r) ?? .other }
            if let u = o["usage"]?.object { readUsage(u) }
            return []
        case "message_stop":
            finished = true
            return [.finished(stop, usage)]
        case "error":
            let e = o["error"]?.object
            throw ModelError.http(status: 0, message: e?["message"]?.string ?? "ошибка потока")
        default:
            return []
        }
    }

    private func readUsage(_ u: [String: JSONValue]) {
        if let n = Int(u["input_tokens"]?.string ?? "") { usage.inputTokens = n }
        if let n = Int(u["output_tokens"]?.string ?? "") { usage.outputTokens = n }
        if let n = Int(u["cache_read_input_tokens"]?.string ?? "") { usage.cacheReadTokens = n }
        if let n = Int(u["cache_creation_input_tokens"]?.string ?? "") { usage.cacheWriteTokens = n }
    }
}

// MARK: - provider

public final class AnthropicProvider: ModelProvider, Sendable {
    public let name = "Anthropic"
    public let modelID: String
    private let apiKey: String
    private let endpoint: URL
    private let addressProblem: String?
    private let session: URLSession
    private let ownsSession: Bool
    package let attemptBudget = Guarded<ModelAttemptBudget?>(nil)
    /// This model once refused `thinking: disabled`: it is left out of the request from then on.
    private let omitThinking: Guarded<Bool>

    /// A plain-http address outside this Mac is never contacted: the key would travel in the open.
    public init(apiKey: String, model: String = "claude-haiku-5-5", baseURL: String = "https://api.anthropic.com", session: URLSession? = nil) {
        self.apiKey = apiKey
        self.modelID = model
        self.omitThinking = Guarded(AnthropicWire.rejectsDisabledThinking(model))
        let official = URL(string: "https://api.anthropic.com") ?? URL(fileURLWithPath: "/")
        switch ProviderCatalog.validate(baseURL: baseURL) {
        case .ok(let url): self.endpoint = url.appendingPathComponent("v1/messages"); self.addressProblem = nil
        case .insecure: self.endpoint = official.appendingPathComponent("v1/messages"); self.addressProblem = "адрес без https: ключ ушёл бы открытым текстом. Допустим http только для этого Mac"
        case .invalid: self.endpoint = official.appendingPathComponent("v1/messages"); self.addressProblem = nil
        }
        if let session { self.session = session; ownsSession = false } else {
            ownsSession = true
            let c = URLSessionConfiguration.ephemeral
            c.httpMaximumConnectionsPerHost = 4
            c.timeoutIntervalForRequest = 60
            c.waitsForConnectivity = false
            c.urlCache = nil
            self.session = URLSession(configuration: c)
        }
    }

    deinit { if ownsSession { session.invalidateAndCancel() } }

    private func makeRequest(body: JSONValue, stream: Bool) throws -> URLRequest {
        var req = URLRequest(url: endpoint)
        req.httpMethod = "POST"
        req.setValue(apiKey, forHTTPHeaderField: "x-api-key")
        req.setValue(AnthropicWire.version, forHTTPHeaderField: "anthropic-version")
        req.setValue("application/json", forHTTPHeaderField: "content-type")
        if stream { req.setValue("text/event-stream", forHTTPHeaderField: "accept") }
        req.httpBody = try JSONEncoder().encode(body)
        return req
    }

    public func stream(_ request: ModelRequest) -> AsyncThrowingStream<ModelEvent, Error> {
        let key = apiKey
        return AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    if let problem = self.addressProblem { throw ModelError.transport(problem) }
                    var attempt = 0
                    while true {
                        try Task.checkCancellation()
                        let omit = self.omitThinking.withLock { $0 }
                        let req = try self.makeRequest(body: AnthropicWire.body(request, model: self.modelID, stream: true, omitThinking: omit), stream: true)
                        try self.attemptBudget.withLock { $0 }?.reserve(retry: attempt > 0)
                        try Task.checkCancellation()
                        let (bytes, response) = try await self.session.bytes(for: req)
                        guard let http = response as? HTTPURLResponse else { throw ModelError.transport("нет HTTP-ответа") }
                        if http.statusCode != 200 {
                            var body = ""
                            for try await line in bytes.lines { try Task.checkCancellation(); body += line; if body.count > 600 { break } }
                            // This model does not take «thinking: disabled» (or a forced tool with it): once without, and remembered.
                            if attempt == 0, !omit, request.speed == .fast, AnthropicWire.isThinkingRejection(status: http.statusCode, body: body) {
                                self.omitThinking.withLock { $0 = true }
                                attempt += 1
                                continue
                            }
                            throw ModelError.http(status: http.statusCode, message: Secrets.redact(Self.errorText(body), secrets: [key]))
                        }
                        let decoder = AnthropicStreamDecoder(streamsReply: true)
                        for try await line in bytes.lines {
                            try Task.checkCancellation()
                            guard line.hasPrefix("data:") else { continue }
                            let payload = line.dropFirst(5).trimmingCharacters(in: .whitespaces)
                            for e in try decoder.feed(payload) { continuation.yield(e) }
                        }
                        if !decoder.finished { throw ModelError.malformed("поток оборвался до конца ответа") }
                        break
                    }
                    continuation.finish()
                } catch is CancellationError {
                    continuation.finish(throwing: CancellationError())
                } catch let e as ModelError {
                    continuation.finish(throwing: e)
                } catch let e as URLError where e.code == .cancelled {
                    continuation.finish(throwing: CancellationError())
                } catch {
                    continuation.finish(throwing: ModelError.transport(Secrets.redact(error.localizedDescription, secrets: [key])))
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    static func errorText(_ body: String) -> String {
        if let o = JSONValue.parse(body)?.object, let e = o["error"]?.object, let m = e["message"]?.string { return m }
        return String(body.prefix(300))
    }

    /// `max_tokens: 0` writes the cache for this exact prefix and bills no output; it also opens the TLS connection.
    public func warmUp(system: String, tools: [ToolSpec], speed: ModelSpeed) async {
        guard addressProblem == nil else { return }
        let r = ModelRequest(system: system, tools: tools, messages: [.user(".")], speed: speed, maxTokens: 0)
        guard let req = try? makeRequest(body: AnthropicWire.body(r, model: modelID, stream: false, warm: true, omitThinking: omitThinking.withLock { $0 }), stream: false) else { return }
        do {
            try attemptBudget.withLock { $0 }?.reserve(warmup: true)
            try Task.checkCancellation()
            _ = try await session.data(for: req)
        } catch { return }
    }
}

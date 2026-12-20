import Foundation

enum OpenAIWire {
    static func body(_ r: ModelRequest, model: String) -> JSONValue {
        var msgs: [JSONValue] = [.object(["role": .string("system"), "content": .string(r.system)])]
        for m in r.messages {
            switch m.role {
            case .user:
                var text = ""
                var images: [JSONValue] = []
                for b in m.blocks {
                    switch b {
                    case .text(let t): text += (text.isEmpty ? "" : "\n") + t
                    case .toolResult(let id, let content, _):
                        msgs.append(.object(["role": .string("tool"), "tool_call_id": .string(id), "content": .string(content)]))
                    case .image(let mediaType, let base64):
                        images.append(.object(["type": .string("image_url"), "image_url": .object(["url": .string("data:\(mediaType);base64,\(base64)")])]))
                    default: break
                    }
                }
                // A tool message cannot carry a picture in this API: it follows as a user message.
                if !images.isEmpty {
                    let lead: JSONValue = .object(["type": .string("text"), "text": .string(text.isEmpty ? "Screenshot:" : text)])
                    msgs.append(.object(["role": .string("user"), "content": .array([lead] + images)]))
                } else if !text.isEmpty { msgs.append(.object(["role": .string("user"), "content": .string(text)])) }
            case .assistant:
                var text = ""
                var calls: [JSONValue] = []
                for b in m.blocks {
                    switch b {
                    case .text(let t): text += t
                    case .toolUse(let c):
                        let args = (try? JSONEncoder().encode(c.input)).map { String(decoding: $0, as: UTF8.self) } ?? "{}"
                        calls.append(.object(["id": .string(c.id), "type": .string("function"),
                                              "function": .object(["name": .string(c.name), "arguments": .string(args)])]))
                    default: break
                    }
                }
                var o: [String: JSONValue] = ["role": .string("assistant"), "content": text.isEmpty ? .null : .string(text)]
                if !calls.isEmpty { o["tool_calls"] = .array(calls) }
                msgs.append(.object(o))
            }
        }
        var o: [String: JSONValue] = [
            "model": .string(model), "stream": .bool(true), "messages": .array(msgs),
            "tools": .array(r.tools.map { t in
                .object(["type": .string("function"), "function": .object(["name": .string(t.name), "description": .string(t.description), "parameters": t.schema])])
            }),
            "tool_choice": .string(r.speed == .fast ? "required" : "auto"),
        ]
        // Reasoning effort only exists on OpenAI's reasoning models; local servers ignore or reject it.
        if model.hasPrefix("gpt-5") || model.hasPrefix("o1") || model.hasPrefix("o3") || model.hasPrefix("o4") {
            o["reasoning_effort"] = .string(r.speed == .fast ? "low" : "medium")
        }
        return .object(o)
    }
}

/// Turns chat-completions chunks into events; a tool call is emitted as soon as the next one starts or the answer ends.
final class OpenAIStreamDecoder {
    private struct Partial { var id = ""; var name = ""; var args = "" }
    private var calls: [Int: Partial] = [:]
    private var emitted = Set<Int>()
    private var stop: ModelStop = .other
    private var usage = ModelUsage()
    private(set) var finished = false

    func feed(_ payload: String) throws -> [ModelEvent] {
        if payload == "[DONE]" {
            finished = true
            return flush() + [.finished(stop, usage)]
        }
        guard let o = JSONValue.parse(payload)?.object else { return [] }
        if let e = o["error"]?.object { throw ModelError.http(status: 0, message: e["message"]?.string ?? "ошибка") }
        var out: [ModelEvent] = []
        if let u = o["usage"]?.object {
            usage.inputTokens = Int(u["prompt_tokens"]?.string ?? "") ?? usage.inputTokens
            usage.outputTokens = Int(u["completion_tokens"]?.string ?? "") ?? usage.outputTokens
        }
        guard case .array(let choices)? = o["choices"], let c = choices.first?.object else { return out }
        if let d = c["delta"]?.object {
            if let t = d["content"]?.string, !t.isEmpty { out.append(.textDelta(t)) }
            if case .array(let tcs)? = d["tool_calls"] {
                for tc in tcs {
                    guard let t = tc.object, let idx = Int(t["index"]?.string ?? "0") else { continue }
                    // A higher index means every lower one is complete.
                    for done in calls.keys.sorted() where done < idx && !emitted.contains(done) { out += emit(done) }
                    var p = calls[idx] ?? Partial()
                    if let id = t["id"]?.string, !id.isEmpty { p.id = id }
                    if let f = t["function"]?.object {
                        if let n = f["name"]?.string, !n.isEmpty { p.name = n }
                        p.args += f["arguments"]?.string ?? ""
                    }
                    calls[idx] = p
                }
            }
        }
        if let r = c["finish_reason"]?.string {
            switch r {
            case "tool_calls": stop = .toolUse
            case "stop": stop = .endTurn
            case "length": stop = .maxTokens
            case "content_filter": stop = .refusal
            default: stop = .other
            }
            out += flush()
        }
        return out
    }

    private func flush() -> [ModelEvent] {
        var out: [ModelEvent] = []
        for k in calls.keys.sorted() where !emitted.contains(k) { out += emit(k) }
        return out
    }

    private func emit(_ idx: Int) -> [ModelEvent] {
        guard let p = calls[idx], !p.name.isEmpty else { return [] }
        emitted.insert(idx)
        let text = p.args.trimmingCharacters(in: .whitespacesAndNewlines)
        let input = text.isEmpty ? JSONValue.object([:]) : (JSONValue.parse(text) ?? .null)
        guard input.object != nil else { return [] }
        return [.toolCall(ToolCall(id: p.id.isEmpty ? "call_\(idx)" : p.id, name: p.name, input: input))]
    }
}

/// OpenAI, Ollama, LM Studio and anything else that speaks `/chat/completions` with tools.
public final class OpenAICompatibleProvider: ModelProvider, @unchecked Sendable {
    public let name: String
    public let modelID: String
    private let apiKey: String?
    private let endpoint: URL
    private let session: URLSession

    public init(apiKey: String?, model: String, baseURL: String, name: String = "OpenAI-совместимый", session: URLSession? = nil) {
        self.apiKey = apiKey
        self.modelID = model
        self.name = name
        let base = URL(string: baseURL) ?? URL(string: "https://api.openai.com/v1")!
        self.endpoint = base.appendingPathComponent("chat/completions")
        if let session { self.session = session } else {
            let c = URLSessionConfiguration.ephemeral
            c.timeoutIntervalForRequest = 120
            c.urlCache = nil
            self.session = URLSession(configuration: c)
        }
    }

    public func stream(_ request: ModelRequest) -> AsyncThrowingStream<ModelEvent, Error> {
        let key = apiKey
        return AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    var req = URLRequest(url: self.endpoint)
                    req.httpMethod = "POST"
                    req.setValue("application/json", forHTTPHeaderField: "content-type")
                    req.setValue("text/event-stream", forHTTPHeaderField: "accept")
                    if let key, !key.isEmpty { req.setValue("Bearer \(key)", forHTTPHeaderField: "authorization") }
                    req.httpBody = try JSONEncoder().encode(OpenAIWire.body(request, model: self.modelID))
                    let (bytes, response) = try await self.session.bytes(for: req)
                    guard let http = response as? HTTPURLResponse else { throw ModelError.transport("нет HTTP-ответа") }
                    if http.statusCode != 200 {
                        var body = ""
                        for try await line in bytes.lines { body += line; if body.count > 600 { break } }
                        throw ModelError.http(status: http.statusCode, message: Secrets.redact(AnthropicProvider.errorText(body), secrets: [key ?? ""]))
                    }
                    let decoder = OpenAIStreamDecoder()
                    for try await line in bytes.lines {
                        try Task.checkCancellation()
                        guard line.hasPrefix("data:") else { continue }
                        for e in try decoder.feed(line.dropFirst(5).trimmingCharacters(in: .whitespaces)) { continuation.yield(e) }
                    }
                    if !decoder.finished { _ = try decoder.feed("[DONE]").map { continuation.yield($0) } }
                    continuation.finish()
                } catch is CancellationError {
                    continuation.finish(throwing: CancellationError())
                } catch let e as ModelError {
                    continuation.finish(throwing: e)
                } catch let e as URLError where e.code == .cancelled {
                    continuation.finish(throwing: CancellationError())
                } catch {
                    continuation.finish(throwing: ModelError.transport(Secrets.redact(error.localizedDescription, secrets: [key ?? ""])))
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    public func warmUp(system: String, tools: [ToolSpec], speed: ModelSpeed) async {
        // Prefix caching is automatic on the server; opening the connection is all there is to do.
        var req = URLRequest(url: endpoint)
        req.httpMethod = "HEAD"
        _ = try? await session.data(for: req)
    }
}

/// A scripted provider: tests and the bench use it to check the stream → engine path without any key.
public final class StubProvider: ModelProvider, @unchecked Sendable {
    public struct Turn: Sendable {
        public var events: [ModelEvent]
        /// Delay before each event, in milliseconds (same length as `events`, or empty for none).
        public var delaysMs: [Int]
        public var failure: ModelError?
        public init(events: [ModelEvent], delaysMs: [Int] = [], failure: ModelError? = nil) {
            self.events = events
            self.delaysMs = delaysMs
            self.failure = failure
        }
    }

    public let name = "Заглушка"
    public let modelID = "stub"
    private let lock = NSLock()
    private var turns: [Turn]
    private var _requests: [ModelRequest] = []
    private var _warmUps = 0

    public init(turns: [Turn]) { self.turns = turns }

    public var requests: [ModelRequest] { lock.withLock { _requests } }
    public var warmUps: Int { lock.withLock { _warmUps } }

    public func stream(_ request: ModelRequest) -> AsyncThrowingStream<ModelEvent, Error> {
        let turn: Turn? = lock.withLock {
            _requests.append(request)
            return turns.isEmpty ? nil : turns.removeFirst()
        }
        return AsyncThrowingStream { continuation in
            let task = Task {
                guard let turn else { continuation.finish(throwing: ModelError.malformed("в заглушке кончились ответы")); return }
                for (i, e) in turn.events.enumerated() {
                    let d = i < turn.delaysMs.count ? turn.delaysMs[i] : 0
                    if d > 0 { try? await Task.sleep(for: .milliseconds(d)) }
                    if Task.isCancelled { continuation.finish(throwing: CancellationError()); return }
                    continuation.yield(e)
                }
                if let f = turn.failure { continuation.finish(throwing: f) } else { continuation.finish() }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    public func warmUp(system: String, tools: [ToolSpec], speed: ModelSpeed) async { lock.withLock { _warmUps += 1 } }
}

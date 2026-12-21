import Foundation

enum OpenAIWire {
    /// Names of OpenAI's reasoning models: only they take `reasoning_effort`.
    static func isReasoningModel(_ model: String) -> Bool {
        let m = model.lowercased()
        return m.hasPrefix("gpt-5") || m.hasPrefix("o1") || m.hasPrefix("o3") || m.hasPrefix("o4")
    }

    /// `forceAuto`: this host rejected `tool_choice: "required"` once, so it is not sent again.
    static func body(_ r: ModelRequest, model: String, capabilities caps: ProviderCapabilities = .default, forceAuto: Bool = false) -> JSONValue {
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
                        // A text-only model gets no picture: the request would fail instead of answering.
                        guard caps.supportsVision else { continue }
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
        let required = r.speed == .fast && caps.supportsToolChoiceRequired && !forceAuto
        var o: [String: JSONValue] = [
            "model": .string(model), "stream": .bool(true), "messages": .array(msgs),
            "tools": .array(r.tools.map { t in
                .object(["type": .string("function"), "function": .object(["name": .string(t.name), "description": .string(t.description), "parameters": ToolSchema.adapt(t.schema, for: caps)])])
            }),
            "tool_choice": .string(required ? "required" : "auto"),
        ]
        // Usage in the stream lets the app count what each answer cost.
        if caps.streamsUsage { o["stream_options"] = .object(["include_usage": .bool(true)]) }
        if caps.supportsCompletionBudget, r.maxTokens > 0 {
            o["max_completion_tokens"] = .number(Double(r.maxTokens))
        }
        // Some compatible endpoints support reasoning effort as well.
        if caps.supportsReasoningEffort || isReasoningModel(model) {
            o["reasoning_effort"] = .string(r.speed == .fast ? "low" : "medium")
        }
        return .object(o)
    }

    /// A 400 that is about `tool_choice` (or a tool call the model failed to write): worth one retry with `auto`.
    static func isToolChoiceRejection(status: Int, body: String) -> Bool {
        guard status == 400 || status == 422 else { return false }
        let b = body.lowercased()
        return ["tool_choice", "tool choice", "tool_use_failed", "failed_generation", "\"required\"", "function calling", "tool use"].contains { b.contains($0) }
    }
}

/// Cuts `<think>…</think>` out of a streamed answer, wherever the chunks break the tags.
struct ThinkTagFilter {
    private var buffer = ""
    private var inside = false
    /// A line break after `</think>` is not part of the answer, even when it arrives in a later chunk.
    private var swallowNewlines = false

    mutating func feed(_ chunk: String) -> String {
        buffer += chunk
        var out = ""
        while true {
            if inside {
                guard let r = buffer.range(of: "</think>") else {
                    // Keep a possible half-written closing tag; everything before it is thought and goes.
                    buffer = String(buffer.suffix(Self.keep(buffer, tag: "</think>")))
                    return out
                }
                buffer.removeSubrange(buffer.startIndex..<r.upperBound)
                inside = false
                swallowNewlines = true
            } else {
                if swallowNewlines {
                    while buffer.first == "\n" { buffer.removeFirst() }
                    if buffer.isEmpty { return out }
                    swallowNewlines = false
                }
                guard let r = buffer.range(of: "<think>") else {
                    let k = Self.keep(buffer, tag: "<think>")
                    out += buffer.dropLast(k)
                    buffer = String(buffer.suffix(k))
                    return out
                }
                out += buffer[buffer.startIndex..<r.lowerBound]
                buffer.removeSubrange(buffer.startIndex..<r.upperBound)
                inside = true
            }
        }
    }

    /// What is left in the buffer when the stream ends: an unfinished tag is plain text again.
    mutating func finish() -> String {
        defer { buffer = "" }
        return inside ? "" : buffer
    }

    /// The longest tail of `s` that could still turn into `tag`.
    private static func keep(_ s: String, tag: String) -> Int {
        var n = min(s.count, tag.count - 1)
        while n > 0 {
            if tag.hasPrefix(String(s.suffix(n))) { return n }
            n -= 1
        }
        return 0
    }
}

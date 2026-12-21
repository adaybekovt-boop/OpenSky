import Foundation

/// Turns chat-completions chunks into events; a tool call is emitted as soon as the next one starts or the answer ends.
final class OpenAIStreamDecoder {
    private struct Partial { var id = ""; var name = ""; var args = "" }
    private var calls: [Int: Partial] = [:]
    private var emitted = Set<Int>()
    private var stop: ModelStop = .other
    private var usage = ModelUsage()
    private var think = ThinkTagFilter()
    private let stripsThinking: Bool
    /// Pass the text of `reply` on while it is being written (the providers do; the recorded-stream tests do not need it).
    private let streamsReply: Bool
    private var replySent: [Int: Int] = [:]
    private(set) var finished = false
    /// A host that sends no call id gets one from here: unique across the turns of one task, so two calls never share a result.
    private let idPrefix = String(UUID().uuidString.prefix(8))

    init(stripsReasoningTags: Bool = false, streamsReply: Bool = false) {
        stripsThinking = stripsReasoningTags
        self.streamsReply = streamsReply
    }

    func feed(_ payload: String) throws -> [ModelEvent] {
        if payload == "[DONE]" {
            finished = true
            var out: [ModelEvent] = []
            if stripsThinking { let rest = think.finish(); if !rest.isEmpty { out.append(.textDelta(rest)) } }
            return out + (try flush()) + [.finished(stop, usage)]
        }
        guard let o = JSONValue.parse(payload)?.object else { return [] }
        if let e = o["error"]?.object { throw ModelError.http(status: 0, message: e["message"]?.string ?? "ошибка") }
        var out: [ModelEvent] = []
        if let u = o["usage"]?.object {
            usage.inputTokens = Int(u["prompt_tokens"]?.string ?? "") ?? usage.inputTokens
            usage.outputTokens = Int(u["completion_tokens"]?.string ?? "") ?? usage.outputTokens
            if let cached = u["prompt_tokens_details"]?.object?["cached_tokens"]?.string, let n = Int(cached) { usage.cacheReadTokens = n }
        }
        guard case .array(let choices)? = o["choices"], let c = choices.first?.object else { return out }
        if let d = c["delta"]?.object {
            if let t = d["content"]?.string, !t.isEmpty {
                let shown = stripsThinking ? think.feed(t) : t
                if !shown.isEmpty { out.append(.textDelta(shown)) }
            }
            if case .array(let tcs)? = d["tool_calls"] {
                for tc in tcs {
                    guard let t = tc.object, let idx = Int(t["index"]?.string ?? "0") else { continue }
                    // A higher index means every lower one is complete.
                    for done in calls.keys.sorted() where done < idx && !emitted.contains(done) { out += try emit(done) }
                    var p = calls[idx] ?? Partial()
                    if let id = t["id"]?.string, !id.isEmpty { p.id = id }
                    if let f = t["function"]?.object {
                        if let n = f["name"]?.string, !n.isEmpty { p.name = n }
                        p.args += f["arguments"]?.string ?? ""
                    }
                    calls[idx] = p
                    if streamsReply, p.name == "reply", let text = PartialJSON.stringValue(forKey: "text", in: p.args) {
                        let (part, total) = PartialJSON.newPart(of: text, afterScalars: replySent[idx] ?? 0)
                        if !part.isEmpty { out.append(.replyDelta(part)); replySent[idx] = total }
                    }
                }
            }
        }
        if let r = c["finish_reason"]?.string {
            switch r {
            case "tool_calls", "function_call": stop = .toolUse
            case "stop": stop = .endTurn
            case "length": stop = .maxTokens
            case "content_filter": stop = .refusal
            default: stop = .other
            }
            out += try flush()
        }
        return out
    }

    private func flush() throws -> [ModelEvent] {
        var out: [ModelEvent] = []
        for k in calls.keys.sorted() where !emitted.contains(k) { out += try emit(k) }
        return out
    }

    /// Arguments of a tool that takes none arrive as «», «null» or «{}» depending on the host: all mean no arguments.
    /// Anything else that is not a JSON object is a broken call, and says so instead of vanishing.
    private func emit(_ idx: Int) throws -> [ModelEvent] {
        guard let p = calls[idx], !p.name.isEmpty else { return [] }
        emitted.insert(idx)
        let text = p.args.trimmingCharacters(in: .whitespacesAndNewlines)
        let input: JSONValue
        if text.isEmpty || text == "null" {
            input = .object([:])
        } else if let parsed = JSONValue.parse(text), parsed.object != nil {
            input = parsed
        } else {
            throw ModelError.malformed("аргументы инструмента \(p.name) обрезаны или не JSON")
        }
        return [.toolCall(ToolCall(id: p.id.isEmpty ? "call_\(idPrefix)_\(idx)" : p.id, name: p.name, input: input))]
    }
}

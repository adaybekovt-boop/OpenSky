import Foundation

/// The messages of xAI's «Realtime Speech to Speech» WebSocket API (the same event family as OpenAI's Realtime API),
/// as plain functions on text: what to send, and what a message from the server means. No connection here, so all of it is
/// tested without a network. Source: docs.x.ai voice realtime reference (endpoint, `session.update`, `input_audio_buffer.append`,
/// `conversation.item.create` with `function_call_output`, `response.function_call_arguments.done`).
public enum RealtimeProtocol {
    public static let defaultModel = "grok-voice-latest"
    /// Samples leave the microphone at 16 kHz mono; the session is told so, nothing is resampled.
    public static let inputRate = 16_000

    /// `wss://<host>/v1/realtime` for the base URL of the service (`https://api.x.ai/v1`). Only https becomes wss; plain http
    /// is accepted for this Mac alone (ws), as everywhere else.
    public static func endpoint(baseURL: String, model: String = defaultModel, reasoningEffort: String = "none") -> URL? {
        guard var parts = URLComponents(string: baseURL.trimmingCharacters(in: CharacterSet(charactersIn: "/ "))),
              let host = parts.host, !host.isEmpty else { return nil }
        switch parts.scheme?.lowercased() {
        case "https", "wss": parts.scheme = "wss"
        case "http", "ws":
            guard ["localhost", "127.0.0.1", "::1"].contains(host) else { return nil }
            parts.scheme = "ws"
        default: return nil
        }
        var path = parts.path
        if path.hasSuffix("/realtime") { path = String(path.dropLast("/realtime".count)) }
        parts.path = path + "/realtime"
        parts.queryItems = [URLQueryItem(name: "model", value: model), URLQueryItem(name: "reasoning.effort", value: reasoningEffort)]
        return parts.url
    }

    // MARK: what the client sends

    public static func sessionUpdate(instructions: String, tools: [ToolSpec], voice: String? = nil) -> String {
        var session: [String: JSONValue] = [
            "instructions": .string(instructions),
            "turn_detection": .object(["type": .string("server_vad")]),
            "audio": .object(["input": .object(["format": .object(["type": .string("audio/pcm"), "rate": .number(Double(inputRate))])])]),
            "tools": .array(tools.map { tool in
                .object(["type": .string("function"),
                         "function": .object(["name": .string(tool.name), "description": .string(tool.description), "parameters": tool.schema])])
            }),
        ]
        if let voice, !voice.isEmpty { session["voice"] = .string(voice) }
        return text(.object(["type": .string("session.update"), "session": .object(session)]))
    }

    /// 16 kHz mono floats as little-endian 16-bit PCM, base64, in one `input_audio_buffer.append`.
    public static func appendAudio(_ samples: [Float]) -> String {
        text(.object(["type": .string("input_audio_buffer.append"), "audio": .string(pcm16(samples).base64EncodedString())]))
    }

    public static func pcm16(_ samples: [Float]) -> Data {
        var data = Data(capacity: samples.count * 2)
        for sample in samples {
            let clipped = max(-1, min(1, sample.isFinite ? sample : 0))
            let value = Int16((clipped * 32767).rounded())
            data.append(UInt8(truncatingIfNeeded: value))
            data.append(UInt8(truncatingIfNeeded: value >> 8))
        }
        return data
    }

    /// The result of a tool call, and the request to go on: two messages in this order.
    public static func toolResult(_ result: String, callID: String, isError: Bool) -> [String] {
        let output = text(.object([isError ? "error" : "result": .string(result)]))
        let item = text(.object(["type": .string("conversation.item.create"),
                                 "item": .object(["type": .string("function_call_output"), "call_id": .string(callID), "output": .string(output)])]))
        return [item, text(.object(["type": .string("response.create")]))]
    }

    // MARK: what the server says

    /// The events one server message stands for (none for the many that need no reaction). An `error` message throws.
    public static func decode(_ message: String) throws -> [RealtimeEvent] {
        guard let object = JSONValue.parse(message)?.object, let type = object["type"]?.string else { return [] }
        switch type {
        case "conversation.item.input_audio_transcription.completed":
            guard let words = object["transcript"]?.string, !words.isEmpty else { return [] }
            return [.transcript(words, final: true)]
        case "conversation.item.input_audio_transcription.updated":
            guard let words = object["transcript"]?.string, !words.isEmpty else { return [] }
            return [.transcript(words, final: false)]
        case "response.output_audio.delta":
            guard let encoded = object["delta"]?.string, let data = Data(base64Encoded: encoded), !data.isEmpty else { return [] }
            return [.audio(data)]
        case "response.function_call_arguments.done":
            guard let name = object["name"]?.string, !name.isEmpty else { throw ModelError.malformed("вызов инструмента без имени") }
            let id = object["call_id"]?.string ?? object["item_id"]?.string ?? UUID().uuidString
            return [.toolCall(ToolCall(id: id, name: name, input: try arguments(object["arguments"]?.string ?? "")))]
        case "response.done":
            return [.finished]
        case "error":
            let detail = object["error"]?.object
            let words = detail?["message"]?.string ?? detail?["code"]?.string ?? "неизвестная ошибка"
            throw ModelError.http(status: 0, message: words)
        default:
            return []
        }
    }

    /// `""` and `null` are an empty object (a tool without parameters); text that is not a JSON object is an error.
    static func arguments(_ raw: String) throws -> JSONValue {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty || trimmed == "null" { return .object([:]) }
        guard let value = JSONValue.parse(trimmed), value.object != nil else { throw ModelError.malformed("аргументы вызова: \(trimmed.prefix(80))") }
        return value
    }

    private static func text(_ value: JSONValue) -> String {
        guard let data = try? JSONEncoder().encode(value) else { return "{}" }
        return String(decoding: data, as: UTF8.self)
    }
}

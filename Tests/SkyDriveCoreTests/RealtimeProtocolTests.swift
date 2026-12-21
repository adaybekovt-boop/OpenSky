import Foundation
import Testing
@testable import SkyDriveCore

@Suite("Grok Voice realtime messages")
struct RealtimeProtocolTests {
    private func json(_ text: String) -> [String: JSONValue] { JSONValue.parse(text)?.object ?? [:] }

    @Test("the address follows the service's own host; http only for this Mac")
    func endpoint() {
        let url = RealtimeProtocol.endpoint(baseURL: "https://api.x.ai/v1")
        #expect(url?.absoluteString == "wss://api.x.ai/v1/realtime?model=grok-voice-latest&reasoning.effort=none")
        #expect(RealtimeProtocol.endpoint(baseURL: "https://api.grok.com/v1/", model: "grok-voice-3.0", reasoningEffort: "high")?.absoluteString
            == "wss://api.grok.com/v1/realtime?model=grok-voice-3.0&reasoning.effort=high")
        #expect(RealtimeProtocol.endpoint(baseURL: "wss://api.x.ai/v1/realtime")?.path == "/v1/realtime")
        #expect(RealtimeProtocol.endpoint(baseURL: "http://example.com/v1") == nil)
        #expect(RealtimeProtocol.endpoint(baseURL: "http://localhost:8080/v1")?.scheme == "ws")
        #expect(RealtimeProtocol.endpoint(baseURL: "ftp://x.ai/v1") == nil)
        #expect(RealtimeProtocol.endpoint(baseURL: "") == nil)
    }

    @Test("session.update carries the prompt, server turn detection, 16 kHz PCM and the tools as functions")
    func sessionUpdate() throws {
        let tool = ToolSpec(name: "window_snapshot", description: "Прочитать окно", schema: .object(["type": .string("object")]))
        let message = json(RealtimeProtocol.sessionUpdate(instructions: "Ты помощник", tools: [tool], voice: "eve"))
        #expect(message["type"]?.string == "session.update")
        let session = try #require(message["session"]?.object)
        #expect(session["instructions"]?.string == "Ты помощник")
        #expect(session["voice"]?.string == "eve")
        #expect(session["turn_detection"]?.object?["type"]?.string == "server_vad")
        let format = session["audio"]?.object?["input"]?.object?["format"]?.object
        #expect(format?["type"]?.string == "audio/pcm")
        #expect(format?["rate"]?.string == "16000")
        let functions = try #require({ () -> [JSONValue]? in if case .array(let a)? = session["tools"] { return a } else { return nil } }())
        #expect(functions.count == 1)
        let fn = functions[0].object
        #expect(fn?["type"]?.string == "function")
        #expect(fn?["function"]?.object?["name"]?.string == "window_snapshot")
        #expect(fn?["function"]?.object?["parameters"]?.object?["type"]?.string == "object")
        #expect(json(RealtimeProtocol.sessionUpdate(instructions: "x", tools: []))["session"]?.object?["voice"] == nil)
    }

    @Test("samples become little-endian 16-bit PCM; clipping and bad numbers are safe")
    func pcm() {
        let data = RealtimeProtocol.pcm16([0, 1, -1, 0.5, 2, -2, .nan, .infinity])
        #expect(data.count == 16)
        let values = stride(from: 0, to: data.count, by: 2).map { Int16(bitPattern: UInt16(data[$0]) | UInt16(data[$0 + 1]) << 8) }
        #expect(values == [0, 32767, -32767, 16384, 32767, -32767, 0, 0])
        let message = json(RealtimeProtocol.appendAudio([0, 1]))
        #expect(message["type"]?.string == "input_audio_buffer.append")
        #expect(Data(base64Encoded: message["audio"]?.string ?? "") == RealtimeProtocol.pcm16([0, 1]))
    }

    @Test("a tool result goes back as function_call_output, then the model is asked to go on")
    func toolResult() {
        let ok = RealtimeProtocol.toolResult("Готово", callID: "call_1", isError: false)
        #expect(ok.count == 2)
        let item = json(ok[0])["item"]?.object
        #expect(json(ok[0])["type"]?.string == "conversation.item.create")
        #expect(item?["type"]?.string == "function_call_output")
        #expect(item?["call_id"]?.string == "call_1")
        #expect(JSONValue.parse(item?["output"]?.string ?? "")?.object?["result"]?.string == "Готово")
        #expect(json(ok[1])["type"]?.string == "response.create")
        let bad = RealtimeProtocol.toolResult("не вышло", callID: "call_2", isError: true)
        #expect(JSONValue.parse(json(bad[0])["item"]?.object?["output"]?.string ?? "")?.object?["error"]?.string == "не вышло")
    }

    @Test("what the server says: transcripts, audio, a tool call, the end of a turn; most messages need no reaction")
    func decode() throws {
        let heard = try RealtimeProtocol.decode(#"{"type":"conversation.item.input_audio_transcription.completed","transcript":"открой браузер"}"#)
        #expect(heard == [.transcript("открой браузер", final: true)])
        let partial = try RealtimeProtocol.decode(#"{"type":"conversation.item.input_audio_transcription.updated","transcript":"открой"}"#)
        #expect(partial == [.transcript("открой", final: false)])
        let audio = try RealtimeProtocol.decode(#"{"type":"response.output_audio.delta","delta":"AAEC"}"#)
        #expect(audio == [.audio(Data([0, 1, 2]))])
        let call = try RealtimeProtocol.decode(#"{"type":"response.function_call_arguments.done","call_id":"c1","name":"click_element","arguments":"{\"query\":\"Отправить\"}"}"#)
        #expect(call == [.toolCall(ToolCall(id: "c1", name: "click_element", input: .object(["query": .string("Отправить")])))])
        #expect(try RealtimeProtocol.decode(#"{"type":"response.done","response":{"status":"completed"}}"#) == [.finished])
        for quiet in [#"{"type":"session.created"}"#, #"{"type":"response.output_audio.done"}"#, "not json", "{}", #"{"type":"response.output_audio.delta","delta":"!!"}"#] {
            #expect(try RealtimeProtocol.decode(quiet).isEmpty, "\(quiet)")
        }
    }

    @Test("a tool without parameters has empty arguments; broken arguments and server errors are errors")
    func errors() throws {
        for raw in ["", "null", "{}"] {
            let message = #"{"type":"response.function_call_arguments.done","call_id":"c","name":"window_snapshot","arguments":"\#(raw)"}"#
            #expect(try RealtimeProtocol.decode(message) == [.toolCall(ToolCall(id: "c", name: "window_snapshot", input: .object([:])))])
        }
        #expect(throws: ModelError.self) { try RealtimeProtocol.decode(#"{"type":"response.function_call_arguments.done","call_id":"c","name":"x","arguments":"{oops"}"#) }
        #expect(throws: ModelError.self) { try RealtimeProtocol.decode(#"{"type":"response.function_call_arguments.done","call_id":"c","arguments":"{}"}"#) }
        #expect(throws: ModelError.http(status: 0, message: "Invalid key")) { try RealtimeProtocol.decode(#"{"type":"error","error":{"code":"x","message":"Invalid key"}}"#) }
    }
}

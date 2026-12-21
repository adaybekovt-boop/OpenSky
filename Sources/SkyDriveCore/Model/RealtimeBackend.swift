import Foundation

/// A speech-to-speech model over one open connection (voice in, voice and tool calls out), as an alternative to the
/// separate ears (Parakeet) + text model path. `GrokRealtimeBackend` (xAI Grok Voice) implements it; nothing
/// selects it until a person turns it on, and it has not been run against a live service. The text path stays the default.
public enum RealtimeEvent: Sendable, Equatable {
    case transcript(String, final: Bool)
    case toolCall(ToolCall)
    case audio(Data)
    case finished
}

public protocol RealtimeBackend: Sendable {
    var name: String { get }
    /// Opens the session; events arrive until `close()` or the end of the turn.
    func open(system: String, tools: [ToolSpec]) async throws -> AsyncThrowingStream<RealtimeEvent, Error>
    /// 16 kHz mono float samples as they are captured.
    func send(audio: [Float]) async throws
    func send(toolResult: String, for callID: String, isError: Bool) async throws
    func close() async
}

public struct RealtimeUnavailable: RealtimeBackend {
    public let name = "none"
    public init() {}
    public func open(system: String, tools: [ToolSpec]) async throws -> AsyncThrowingStream<RealtimeEvent, Error> {
        throw ModelError.http(status: 0, message: "Голосовая модель напрямую не подключена")
    }
    public func send(audio: [Float]) async throws {}
    public func send(toolResult: String, for callID: String, isError: Bool) async throws {}
    public func close() async {}
}

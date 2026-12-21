import Foundation

/// A speech-to-speech session with xAI Grok Voice over one WebSocket (`RealtimeBackend`): microphone samples go up as PCM, the
/// transcript of what was said, spoken-answer audio and tool calls come back. The messages themselves are in `RealtimeProtocol`.
/// It is a second path next to the ears + text model; the text path stays the default, and nothing selects this one until a
/// person turns it on. The key is the one stored for the service and its host.
public actor GrokRealtimeBackend: RealtimeBackend {
    public nonisolated let name = "grok-voice"
    private let apiKey: String
    private let baseURL: String
    private let model: String
    private var socket: URLSessionWebSocketTask?
    private let session = URLSession(configuration: .ephemeral)

    public init(apiKey: String, baseURL: String = "https://api.x.ai/v1", model: String = RealtimeProtocol.defaultModel) {
        self.apiKey = apiKey
        self.baseURL = baseURL
        self.model = model
    }

    /// The backend for a model slot that points at xAI and has a key; nil otherwise.
    public static func make(for slot: ModelSlot) -> GrokRealtimeBackend? {
        guard slot.providerID == .xai, let key = slot.apiKey(), !key.isEmpty else { return nil }
        return GrokRealtimeBackend(apiKey: key, baseURL: slot.baseURL)
    }

    public func open(system: String, tools: [ToolSpec]) async throws -> AsyncThrowingStream<RealtimeEvent, Error> {
        guard !apiKey.isEmpty else { throw ModelError.noKey }
        guard let url = RealtimeProtocol.endpoint(baseURL: baseURL, model: model) else {
            throw ModelError.malformed("адрес голосового сервиса: \(baseURL)")
        }
        await close()
        var request = URLRequest(url: url)
        request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        let task = session.webSocketTask(with: request)
        socket = task
        task.resume()
        try await task.send(.string(RealtimeProtocol.sessionUpdate(instructions: system, tools: tools)))
        let handle = SocketHandle(task: task)
        return AsyncThrowingStream { continuation in
            let reader = Task {
                do {
                    while !Task.isCancelled {
                        let message = try await handle.task.receive()
                        guard case .string(let text) = message else { continue }
                        for event in try RealtimeProtocol.decode(text) { continuation.yield(event) }
                    }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in
                reader.cancel()
                handle.task.cancel(with: .normalClosure, reason: nil)
            }
        }
    }

    public func send(audio: [Float]) async throws {
        guard let socket, !audio.isEmpty else { return }
        try await socket.send(.string(RealtimeProtocol.appendAudio(audio)))
    }

    public func send(toolResult: String, for callID: String, isError: Bool) async throws {
        guard let socket else { return }
        for message in RealtimeProtocol.toolResult(toolResult, callID: callID, isError: isError) {
            try await socket.send(.string(message))
        }
    }

    public func close() async {
        socket?.cancel(with: .normalClosure, reason: nil)
        socket = nil
    }

    /// The task is handed to the reader task and used there only.
    // Not Sendable on its own in every SDK: `URLSessionWebSocketTask` (the reader task is the only user).
    private struct SocketHandle: @unchecked Sendable { let task: URLSessionWebSocketTask }
}

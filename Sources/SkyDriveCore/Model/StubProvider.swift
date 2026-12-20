import Foundation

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

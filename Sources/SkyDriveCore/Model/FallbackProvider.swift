import Foundation

/// Two services as one: the first answers, the second takes over when the first is out of limit, down or has a wrong key,
/// and gets the request at once when it carries a screenshot the first cannot see.
public final class FallbackProvider: ModelProvider, Sendable {
    public let primary: any ModelProvider
    public let secondary: any ModelProvider
    /// Called (off the main thread) when the second service answers instead of the first: its name and the reason.
    public var onSwitch: (@Sendable (_ to: String, _ reason: String) -> Void)? {
        get { switchHandler.withLock { $0 } }
        set { switchHandler.withLock { $0 = newValue } }
    }
    private let switchHandler = Guarded<(@Sendable (_ to: String, _ reason: String) -> Void)?>(nil)

    public init(primary: any ModelProvider, secondary: any ModelProvider) {
        self.primary = primary
        self.secondary = secondary
    }

    public var name: String { primary.name }
    public var modelID: String { primary.modelID }
    /// What the pair can do: it sees if either one does (a request with a picture goes to the one that sees).
    public var capabilities: ProviderCapabilities {
        var c = primary.capabilities
        c.supportsVision = primary.capabilities.supportsVision || secondary.capabilities.supportsVision
        return c
    }

    static func carriesImage(_ r: ModelRequest) -> Bool {
        r.messages.contains { m in m.blocks.contains { if case .image = $0 { return true } else { return false } } }
    }

    /// Whether another service should be tried after `error`. A stop requested by the user never is.
    static func worthSwitching(after error: Error) -> Bool {
        if error is CancellationError { return false }
        if let e = error as? ModelError, case .refused = e { return false }
        return true
    }

    static func reason(_ error: Error) -> String {
        if let e = error as? ModelError {
            switch e {
            case .http(let s, _): return s == 429 ? "лимит запросов" : (s == 401 || s == 403 ? "ключ не принят" : "ошибка \(s)")
            case .noKey: return "нет ключа"
            case .transport: return "нет связи"
            case .malformed: return "непонятный ответ"
            case .refused: return "отказ"
            }
        }
        return "сбой"
    }

    public func stream(_ request: ModelRequest) -> AsyncThrowingStream<ModelEvent, Error> {
        let first = primary, second = secondary
        let seesFirst = first.capabilities.supportsVision
        let seesSecond = second.capabilities.supportsVision
        let picture = Self.carriesImage(request)
        let ranked: [any ModelProvider] = (picture && !seesFirst && seesSecond) ? [second, first] : [first, second]
        // A screenshot is never handed to a service that cannot see it: it would answer as if it had looked.
        let order: [any ModelProvider] = (picture && (seesFirst || seesSecond)) ? ranked.filter { $0.capabilities.supportsVision } : ranked
        let notify = onSwitch
        return AsyncThrowingStream { continuation in
            let task = Task {
                var lastError: Error?
                if !Task.isCancelled, picture, !seesFirst, seesSecond { notify?(second.name, "изображение") }
                for (i, provider) in order.enumerated() {
                    if Task.isCancelled { continuation.finish(throwing: CancellationError()); return }
                    var yielded = false
                    do {
                        for try await e in provider.stream(request) {
                            try Task.checkCancellation()
                            yielded = true
                            continuation.yield(e)
                        }
                        continuation.finish()
                        return
                    } catch {
                        // Once the user has seen part of an answer it cannot be taken back and redone elsewhere.
                        if Task.isCancelled || yielded || !Self.worthSwitching(after: error) || i == order.count - 1 {
                            continuation.finish(throwing: error)
                            return
                        }
                        lastError = error
                        notify?(order[i + 1].name, Self.reason(error))
                    }
                }
                continuation.finish(throwing: lastError ?? ModelError.noKey)
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    public func warmUp(system: String, tools: [ToolSpec], speed: ModelSpeed) async {
        await primary.warmUp(system: system, tools: tools, speed: speed)
    }
}

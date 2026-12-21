import Foundation

/// Two presses of the same key in a row inside `interval`: the instant stop (Esc Esc).
/// Pure so that the event tap and the tests drive exactly the same code.
public struct DoubleTapDetector: Sendable {
    public var interval: TimeInterval
    private var lastPress: TimeInterval?

    public init(interval: TimeInterval = 0.65) { self.interval = interval }

    /// Feeds one press of the watched key. Returns true on the second press that follows the first fast enough.
    public mutating func press(at time: TimeInterval) -> Bool {
        if let last = lastPress, time - last <= interval, time >= last {
            lastPress = nil
            return true
        }
        lastPress = time
        return false
    }

    /// Any other key between the two presses breaks the pair.
    public mutating func otherKey() { lastPress = nil }
}

/// Remembers when the real user last touched the mouse or the keyboard. The engine does not start a new step
/// until the user has been quiet for `quiet` seconds. Events the engine posts itself never count (see `SyntheticEvent`).
public final class UserActivityGate: Sendable {
    private let last = Guarded<TimeInterval>(-.infinity)
    public let quiet: TimeInterval
    private let clock: @Sendable () -> TimeInterval

    public init(quiet: TimeInterval = 0.7, clock: @escaping @Sendable () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }) {
        self.quiet = quiet
        self.clock = clock
    }

    public func touch() {
        let t = clock()
        last.withLock { $0 = t }
    }

    public var isActive: Bool {
        let t = clock()
        return last.withLock { t - $0 < quiet }
    }

    /// Seconds until the user counts as idle again (0 when already idle).
    public var remaining: TimeInterval {
        let t = clock()
        return last.withLock { max(0, quiet - (t - $0)) }
    }
}

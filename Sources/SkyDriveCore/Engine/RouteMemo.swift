import Foundation

/// The router's answer for a text, kept for a few seconds: the interim preview of the last words and the final run
/// of the same words ask once, a miss is never worked out twice. Keyed by the text and the router policy.
final class RouteMemo<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var entries: [(key: String, value: Value, at: Date)] = []
    private let capacity: Int
    private let lifetime: TimeInterval
    private let now: () -> Date

    init(capacity: Int = 8, lifetime: TimeInterval = 5, now: @escaping () -> Date = { Date() }) {
        self.capacity = capacity
        self.lifetime = lifetime
        self.now = now
    }

    func value(_ text: String, policy: String, compute: (String) -> Value) -> Value {
        let key = policy + "\u{1F}" + text
        let t = now()
        if let hit: Value = lock.withLock({
            entries.removeAll { t.timeIntervalSince($0.at) > lifetime }
            return entries.first { $0.key == key }?.value
        }) { return hit }
        let v = compute(text)
        lock.withLock {
            entries.removeAll { $0.key == key }
            entries.append((key, v, t))
            if entries.count > capacity { entries.removeFirst(entries.count - capacity) }
        }
        return v
    }

    func clear() { lock.withLock { entries.removeAll() } }
}

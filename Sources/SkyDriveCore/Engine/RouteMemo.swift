import Foundation

/// The router's answer for a text, kept for a few seconds: the interim preview of the last words and the final run
/// of the same words ask once, a miss is never worked out twice. Keyed by the text and the router policy.
final class RouteMemo<Value: Sendable>: Sendable {
    private let entries = Guarded<[(key: String, value: Value, at: Date)]>([])
    private let capacity: Int
    private let lifetime: TimeInterval
    private let now: @Sendable () -> Date

    init(capacity: Int = 8, lifetime: TimeInterval = 5, now: @escaping @Sendable () -> Date = { Date() }) {
        self.capacity = capacity
        self.lifetime = lifetime
        self.now = now
    }

    func value(_ text: String, policy: String, compute: (String) -> Value) -> Value {
        let key = policy + "\u{1F}" + text
        let t = now()
        let lifetime = self.lifetime, capacity = self.capacity
        if let hit: Value = entries.withLock({ list in
            list.removeAll { t.timeIntervalSince($0.at) > lifetime }
            return list.first { $0.key == key }?.value
        }) { return hit }
        let v = compute(text)
        entries.withLock { list in
            list.removeAll { $0.key == key }
            list.append((key, v, t))
            if list.count > capacity { list.removeFirst(list.count - capacity) }
        }
        return v
    }

    func clear() { entries.withLock { $0.removeAll() } }
}

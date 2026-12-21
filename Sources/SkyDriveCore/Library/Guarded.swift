import Foundation

/// State that several threads and tasks share, behind a lock. Plan §7.2.1: this is the one `@unchecked Sendable`
/// of the family. The state is private and can be reached only inside `withLock`, so a class that keeps all of its
/// mutable state in a `Guarded` (and everything else in `let`) is a plain `Sendable` and the compiler checks the rest.
///
/// Rules for the closure given to `withLock`: it runs with the lock held, so it must be short, must not call
/// `withLock` on the same object again (the lock is not recursive), must not wait (`await`, locks of other objects
/// that may call back) and must not let a reference into the state escape.
/// `Mutex` from `Synchronization` would do the same, but it needs macOS 15 and the target is macOS 14.
public final class Guarded<State>: @unchecked Sendable {
    private let lock = NSLock()
    private var state: State

    public init(_ initial: State) { state = initial }

    /// Runs `body` with exclusive access to the state and returns what it returns (or rethrows what it throws).
    public func withLock<R>(_ body: (inout State) throws -> R) rethrows -> R {
        lock.lock()
        defer { lock.unlock() }
        return try body(&state)
    }
}

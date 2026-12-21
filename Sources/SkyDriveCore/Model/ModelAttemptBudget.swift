import Foundation

/// One optional ceiling shared by both providers, all speeds, retries and warmups
/// of an isolated benchmark. The normal app does not install a budget.
/// Reserve the caller's *upper bound* per attempt, never an estimate from a
/// successful reply. Even a dropped connection may have incurred the full cost.
package final class ModelAttemptBudget: Sendable {
    package struct Counts: Sendable {
        package fileprivate(set) var attempts = 0
        package fileprivate(set) var retries = 0
        package fileprivate(set) var warmups = 0
        package fileprivate(set) var reservedCents = 0
    }

    private let state = Guarded(Counts())
    private let limit: Int
    private let reservation: Int

    package init?(calls: Int, cents: Int, reserveCents: Int) {
        guard calls > 0, reserveCents > 0, cents >= reserveCents else { return nil }
        limit = min(calls, cents / reserveCents)
        reservation = reserveCents
    }

    package var counts: Counts { state.withLock { $0 } }
    package var exhausted: Bool { counts.attempts >= limit }

    func reserve(retry: Bool = false, warmup: Bool = false) throws {
        try Task.checkCancellation()
        try state.withLock { s in
            guard s.attempts < limit else { throw ModelError.refused("Исчерпан лимит тестовых запросов.") }
            s.attempts += 1
            if retry { s.retries += 1 }
            if warmup { s.warmups += 1 }
            s.reservedCents += reservation
        }
    }
}

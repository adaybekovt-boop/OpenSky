import Foundation

/// What one finished step needs to be taken back: ops that restore the state it found.
public struct UndoRecord: Sendable, Equatable {
    /// What the step did, in words («Громкость 70%»).
    public let title: String
    /// Ops that bring the old state back, in the order to run.
    public let inverse: [OpCall]

    public init(title: String, inverse: [OpCall]) {
        self.title = title
        self.inverse = inverse
    }
}

/// One command that can be taken back, as a whole.
public struct UndoEntry: Sendable, Equatable, Identifiable {
    public let id: UUID
    /// What was done, in words, for the «↩ Отменить» button.
    public let title: String
    /// Ops that take it back: the newest change first.
    public let inverse: [OpCall]
    public let createdAt: Date

    public init(id: UUID = UUID(), title: String, inverse: [OpCall], createdAt: Date) {
        self.id = id
        self.title = title
        self.inverse = inverse
        self.createdAt = createdAt
    }
}

/// «Отмени», «верни как было», the ↩ button: the last reversible command comes back the way it was.
/// One entry per command (all its steps together), newest on top, a few minutes old at most.
public final class UndoCenter: Sendable {
    public let capacity: Int
    /// After this, an entry is no longer offered: «отмени» half an hour later should not change something the user forgot.
    public let lifetime: TimeInterval
    private let now: @Sendable () -> Date
    private struct State {
        var stack: [UndoEntry] = []
        var onChange: (@Sendable (UndoEntry?) -> Void)?
    }
    private let state = Guarded(State())

    public init(capacity: Int = 20, lifetime: TimeInterval = 10 * 60, now: @escaping @Sendable () -> Date = { Date() }) {
        self.capacity = max(1, capacity)
        self.lifetime = lifetime
        self.now = now
    }

    /// Called with the entry now on top (nil: nothing to undo) whenever that changes.
    public var onChange: (@Sendable (UndoEntry?) -> Void)? {
        get { state.withLock { $0.onChange } }
        set { state.withLock { $0.onChange = newValue } }
    }

    /// Records one command. Its steps are taken back newest first; within a step its ops keep their order.
    @discardableResult
    public func record(title: String? = nil, steps: [UndoRecord], continuingLevel: Bool = false) -> UndoEntry? {
        let inverse = steps.reversed().flatMap(\.inverse)
        guard !inverse.isEmpty else { return nil }
        let name = title ?? Self.title(for: steps)
        let time = now()
        let (entry, cb) = state.withLock { s in
            var restore = inverse
            if continuingLevel, inverse.count == 1, let previous = s.stack.last, previous.inverse.count == 1,
               ["vol.set","bright.set"].contains(inverse[0].name), previous.inverse[0].name == inverse[0].name,
               time.timeIntervalSince(previous.createdAt) <= min(90, lifetime) {
                restore = previous.inverse
                s.stack.removeLast()
            }
            let entry = UndoEntry(title: name, inverse: restore, createdAt: time)
            s.stack.append(entry)
            if s.stack.count > capacity { s.stack.removeFirst(s.stack.count - capacity) }
            return (entry, s.onChange)
        }
        cb?(entry)
        return entry
    }

    /// The entry «отмени» would take back now, if any.
    public var latest: UndoEntry? {
        let t = now()
        return state.withLock { s in Self.prune(&s.stack, at: t, lifetime: lifetime); return s.stack.last }
    }

    public var count: Int {
        let t = now()
        return state.withLock { s in Self.prune(&s.stack, at: t, lifetime: lifetime); return s.stack.count }
    }

    public var canUndo: Bool { latest != nil }

    /// Takes the newest entry off the stack (to run its inverse).
    public func pop() -> UndoEntry? {
        let t = now()
        let (e, top, cb): (UndoEntry?, UndoEntry?, (@Sendable (UndoEntry?) -> Void)?) = state.withLock { s in
            Self.prune(&s.stack, at: t, lifetime: lifetime)
            let e = s.stack.popLast()
            return (e, s.stack.last, s.onChange)
        }
        if e != nil { cb?(top) }
        return e
    }

    /// Puts an entry back on top, with its original age: what an undo could not finish stays available.
    public func restore(_ entry: UndoEntry) {
        let cb = push(entry)
        cb?(entry)
    }

    /// Everything forgotten (a privacy wipe, a new session).
    public func clear() {
        let cb: (@Sendable (UndoEntry?) -> Void)? = state.withLock { s in
            let had = !s.stack.isEmpty
            s.stack.removeAll()
            return had ? s.onChange : nil
        }
        cb?(nil)
    }

    /// Puts the entry on the stack (the oldest fall off past `capacity`); returns the listener to tell.
    private func push(_ entry: UndoEntry) -> (@Sendable (UndoEntry?) -> Void)? {
        state.withLock { s in
            s.stack.append(entry)
            if s.stack.count > capacity { s.stack.removeFirst(s.stack.count - capacity) }
            return s.onChange
        }
    }

    private static func prune(_ stack: inout [UndoEntry], at t: Date, lifetime: TimeInterval) {
        stack.removeAll { t.timeIntervalSince($0.createdAt) > lifetime }
    }

    static func title(for steps: [UndoRecord]) -> String {
        let parts = steps.map(\.title).filter { !$0.isEmpty }
        let joined = parts.joined(separator: "; ")
        if joined.isEmpty { return "Последнее действие" }
        return joined.count > 70 ? String(joined.prefix(70)) + "…" : joined
    }
}

/// The phrases that mean «take back what you just did», said on their own.
/// «отмена», «стоп», «cancel» stay what they were (stop, a withdrawn phrase); with an open question every one of them is «нет».
public enum UndoIntent {
    static let phrases: Set<String> = [
        "отмени", "отмени это", "отмени последнее", "отмени последнее действие", "отмени действие", "отмени последнюю команду",
        "отмени что сделал", "отмени то что сделал", "отмени то что ты сделал", "отменить последнее действие", "отменить",
        "верни как было", "верни все как было", "верни всё как было", "верни назад", "верни обратно", "верни как раньше",
        "верни все обратно", "верни всё обратно", "верни все назад", "верни всё назад", "сделай как было", "сделай всё как было",
        "сделай все как было", "откати", "откати назад", "откати это", "откати последнее", "откати последнее действие",
        "отмена последнего действия", "отмени изменения", "верни прежнее", "шаг назад",
        "undo", "undo that", "undo it", "undo the last action", "revert that", "put it back", "take it back",
    ]
    static let leading: Set<String> = ["ой", "упс", "блин", "нет", "пожалуйста", "слушай", "давай", "ну", "так", "ладно", "please", "oops"]
    static let trailing: Set<String> = ["пожалуйста", "please", "быстро", "скорее"]

    public static func normalize(_ text: String) -> String {
        let lowered = text.lowercased().replacingOccurrences(of: "ё", with: "е")
        let cleaned = String(lowered.map { $0.isLetter || $0.isNumber ? $0 : " " })
        return cleaned.split(separator: " ").joined(separator: " ")
    }

    /// The whole phrase is an undo request (fillers around it allowed), not a part of a longer command.
    public static func matches(_ text: String) -> Bool {
        var words = normalize(text).split(separator: " ").map(String.init)
        while let f = words.first, leading.contains(f), words.count > 1 { words.removeFirst() }
        while let l = words.last, trailing.contains(l), words.count > 1 { words.removeLast() }
        guard !words.isEmpty, words.count <= 6 else { return false }
        let phrase = words.joined(separator: " ")
        return phrases.contains(phrase) || phrases.contains(phrase.replacingOccurrences(of: "все", with: "всё"))
    }
}

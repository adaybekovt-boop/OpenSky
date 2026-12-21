import Foundation

/// Which run the screen is about. Engine events carry no run number, so the UI keeps one: every accepted command takes a
/// ticket, «Стоп» voids everything taken so far, and whatever arrives for a void or older run stays in history only.
public struct RunGate: Sendable, Equatable {
    public struct Ticket: Hashable, Sendable {
        public let id: Int
        public let begunAt: Date
    }

    public enum Verdict: Equatable, Sendable { case current, superseded, stopped }

    /// What an engine event is worth after «Стоп».
    public enum EventClass: Sendable {
        /// A step, a caption, a question, a reply: belongs to one run.
        case run
        /// Puts something away or reports what really happened (undo of finished steps): always let through.
        case cleanup
        /// Not part of any run (a timer that fired).
        case timer
    }

    private var latest = 0
    private var voidThrough = 0
    private var stoppedAt: Date?
    private var voice: [Ticket] = []
    public private(set) var eventsOpen = true

    public init() {}

    public mutating func begin(at now: Date, voice isVoice: Bool) -> Ticket {
        latest += 1
        let ticket = Ticket(id: latest, begunAt: now)
        if isVoice {
            voice.append(ticket)
            if voice.count > 16 { voice.removeFirst(voice.count - 16) }
        }
        return ticket
    }

    /// The old run is unwinding: what it still sends is not shown.
    public mutating func closeEvents() { eventsOpen = false }

    /// The run of `ticket` starts to act: its events are shown, unless «Стоп» or a newer command came first.
    public mutating func openEvents(for ticket: Ticket) {
        if verdict(ticket) == .current { eventsOpen = true }
    }

    public mutating func stop(at now: Date) {
        voidThrough = latest
        stoppedAt = now
        eventsOpen = false
    }

    public func verdict(_ ticket: Ticket) -> Verdict {
        if ticket.id <= voidThrough { return .stopped }
        return ticket.id < latest ? .superseded : .current
    }

    /// A spoken command's outcome does not carry its ticket, only when its words were ready. It belongs to the voice
    /// ticket taken right after that moment (tickets whose run never started are skipped over and dropped). A run that
    /// made a second trace later on (a retry through the model) has a later moment: it is the newest ticket before it.
    public mutating func verdictForVoice(textReady: Date) -> Verdict {
        var mine: Ticket?
        let earliest = textReady.addingTimeInterval(-0.05), latestStart = textReady.addingTimeInterval(1)
        if let index = voice.firstIndex(where: { $0.begunAt >= earliest && $0.begunAt <= latestStart })
            ?? voice.lastIndex(where: { $0.begunAt < earliest }) {
            mine = voice[index]
            voice.removeFirst(index + 1)
        }
        if let stoppedAt, textReady <= stoppedAt { return .stopped }
        return mine.map(verdict) ?? .current
    }

    public func admits(_ event: EventClass) -> Bool {
        switch event {
        case .run: return eventsOpen
        case .cleanup, .timer: return true
        }
    }
}

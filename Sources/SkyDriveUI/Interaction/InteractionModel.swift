import Foundation
import SkyDriveCore

/// The life of a command as the screen and the speakers see it: submitted, maybe stopped or replaced, finished.
/// The view model owns one; every path (text, voice, undo) goes through it.
@MainActor public final class InteractionModel {
    public private(set) var gate = RunGate()
    /// The result of the current run, while it is worth showing.
    public private(set) var result: ResultPresentation?
    public let sounds: SoundDirector

    public init(sounds: SoundDirector) { self.sounds = sounds }

    /// A command was accepted: the previous result leaves the screen.
    public func submit(voice: Bool, at now: Date = Date()) -> RunGate.Ticket {
        result = nil
        sounds.cancelPending()
        let ticket = gate.begin(at: now, voice: voice)
        if voice { sounds.accepted(run: ticket.id) }
        return ticket
    }

    public func closeEvents() { gate.closeEvents() }
    public func openEvents(for ticket: RunGate.Ticket) { gate.openEvents(for: ticket) }

    public func stop(at now: Date = Date()) {
        gate.stop(at: now)
        sounds.cancelPending()
        result = .stoppedByUser
    }

    /// The outcome of a typed command. Nil: it is stale and belongs to history only.
    public func complete(_ ticket: RunGate.Ticket, trace: UUID, facts: RunFacts) -> ResultPresentation? {
        guard gate.verdict(ticket) == .current else { return nil }
        return show(trace: trace, facts: facts)
    }

    /// The outcome of a spoken command (matched by when its words were ready).
    public func completeVoice(textReady: Date, trace: UUID, facts: RunFacts) -> ResultPresentation? {
        guard gate.verdictForVoice(textReady: textReady) == .current else { return nil }
        return show(trace: trace, facts: facts)
    }

    public func clearResult() { result = nil }

    private func show(trace: UUID, facts: RunFacts) -> ResultPresentation {
        let shown = ResultPresentation.make(facts)
        result = shown
        sounds.finished(trace: trace, cue: shown.cue)
        return shown
    }
}

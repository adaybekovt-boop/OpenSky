import Foundation

/// How the microphone is listening.
public enum ListenMode: String, Sendable, Equatable {
    /// Hands-free call: the phrase ends on a pause, and the microphone comes back after every command.
    case handsFree
    /// Held hotkey: no end on pauses; letting go runs the phrase at once.
    case pushToTalk
    /// One phrase only (a spoken «да» / «нет», a single command).
    case once
}

/// The one state of a voice/text session. Every flag the UI shows is read from it, so they cannot disagree:
/// the microphone cannot be «listening» while an old question waits, a spinner cannot outlive its run.
public enum SessionState: Sendable, Equatable {
    case idle
    case startingMic(ListenMode)
    case listening(ListenMode)
    /// The final words are in; the router or the model has not started acting yet.
    case routing
    case executing(thinking: Bool)
    /// A step waits for «да». `listening`: the microphone is open for the spoken answer.
    case awaitingConfirmation(listening: Bool)
    case stopping
    case error(String)

    public var isBusy: Bool {
        switch self {
        case .routing, .executing, .awaitingConfirmation, .stopping: return true
        default: return false
        }
    }

    public var isMicOn: Bool {
        switch self {
        case .startingMic, .listening, .awaitingConfirmation(listening: true): return true
        default: return false
        }
    }
}

/// What happened, from the microphone, the user, the engine or the run.
public enum SessionEvent: Sendable, Equatable {
    case micRequested(ListenMode)
    case micStarted
    case micFailed(String)
    /// The user closed the input, pressed the mic button, typed, or the capture ended without a phrase.
    case micClosed
    /// The phrase is over and goes to the router (the capture is closed by the controller).
    case phraseHeard
    /// The capture ended without a command (silence, a withdrawn phrase): the call itself goes on.
    case captureEnded
    case commandSubmitted
    /// The engine says what it is doing (`AgentEvent.phase`).
    case engine(AgentPhase)
    /// A spoken «да» / «нет» answered the open question.
    case answerHeard
    case runFinished(error: String?)
    case stopRequested
    case stopped
}

/// The state, plus whether a hands-free call is on. A pure reducer: `reduce` returns nil for a transition that
/// cannot happen (a late engine event after the run ended, an answer with no question), and nothing changes.
public struct SessionMachine: Sendable, Equatable {
    public private(set) var state: SessionState
    /// Hands-free call: after a command the microphone comes back by itself, until the user ends the call.
    public private(set) var callActive: Bool

    public init(state: SessionState = .idle, callActive: Bool = false) {
        self.state = state
        self.callActive = callActive
    }

    /// Applies `event`; false (and no change) when it cannot happen in this state.
    @discardableResult
    public mutating func send(_ event: SessionEvent) -> Bool {
        guard let next = Self.reduce(self, event) else { return false }
        self = next
        return true
    }

    public static func reduce(_ m: SessionMachine, _ e: SessionEvent) -> SessionMachine? {
        var n = m
        switch e {
        case .micRequested(let mode):
            if mode == .handsFree { n.callActive = true }
            if mode == .pushToTalk { n.callActive = false }
            switch m.state {
            case .idle, .error, .executing, .routing:
                // While a command runs, a new phrase may be spoken: it will replace the command.
                n.state = .startingMic(mode)
            case .awaitingConfirmation:
                n.state = .awaitingConfirmation(listening: true)
            case .startingMic, .listening:
                // Already on: only the call flag may change.
                guard n.callActive != m.callActive else { return nil }
            case .stopping:
                return nil
            }
        case .micStarted:
            switch m.state {
            case .startingMic(let mode): n.state = .listening(mode)
            case .awaitingConfirmation(listening: true): break
            default: return nil
            }
        case .micFailed(let why):
            n.callActive = false          // a broken microphone must not restart itself in a loop
            switch m.state {
            case .awaitingConfirmation: n.state = .awaitingConfirmation(listening: false)
            case .routing, .executing, .stopping: break
            default: n.state = .error(why)
            }
        case .micClosed:
            n.callActive = false
            switch m.state {
            case .startingMic, .listening: n.state = .idle
            case .awaitingConfirmation(listening: true): n.state = .awaitingConfirmation(listening: false)
            default: guard m.callActive else { return nil }
            }
        case .phraseHeard:
            switch m.state {
            case .listening, .awaitingConfirmation(listening: true): n.state = .routing   // a new command closes the question
            default: return nil
            }
        case .captureEnded:
            switch m.state {
            case .startingMic, .listening: n.state = .idle
            case .awaitingConfirmation(listening: true): n.state = .awaitingConfirmation(listening: false)
            default: return nil
            }
        case .commandSubmitted:
            n.state = .routing
        case .engine(let phase):
            switch (phase, m.state) {
            case (.thinking, .routing), (.thinking, .executing), (.thinking, .awaitingConfirmation):
                n.state = .executing(thinking: true)
            case (.acting, .routing), (.acting, .executing), (.acting, .awaitingConfirmation):
                n.state = .executing(thinking: false)
            case (.awaitingConfirmation, .routing), (.awaitingConfirmation, .executing):
                n.state = .awaitingConfirmation(listening: false)
            case (.awaitingConfirmation, .startingMic), (.awaitingConfirmation, .listening):
                // The run asks while the microphone is already open for the next phrase: that phrase may be the
                // answer («да» goes to the question, any other command closes it), so the question is not lost.
                n.state = .awaitingConfirmation(listening: true)
            case (.awaitingConfirmation, .awaitingConfirmation):
                return nil
            default:
                // .idle and .listening are not the engine's to decide; events for a run that is over change nothing.
                return nil
            }
        case .answerHeard:
            guard case .awaitingConfirmation = m.state else { return nil }
            n.state = .executing(thinking: false)
        case .runFinished(let error):
            switch m.state {
            case .routing, .executing, .awaitingConfirmation, .stopping:
                n.state = error.map(SessionState.error) ?? .idle
            case .startingMic, .listening:
                // The next phrase is already being heard: the old run ending changes nothing on screen.
                return nil
            case .idle, .error:
                return nil
            }
        case .stopRequested:
            switch m.state {
            case .routing, .executing, .awaitingConfirmation: n.state = .stopping
            case .startingMic, .listening: n.state = m.callActive ? m.state : .idle
            case .error: n.state = .idle
            case .idle, .stopping: return nil
            }
        case .stopped:
            guard case .stopping = m.state else { return nil }
            n.state = .idle
        }
        return n
    }

    // MARK: what the UI reads

    public var isListening: Bool {
        switch state {
        case .listening, .awaitingConfirmation(listening: true): return true
        default: return false
        }
    }

    public var isStartingMic: Bool { if case .startingMic = state { return true } else { return false } }

    /// The engine phase as the island shows it.
    public var agentPhase: AgentPhase {
        switch state {
        case .executing(let thinking): return thinking ? .thinking : .acting
        case .awaitingConfirmation: return .awaitingConfirmation
        default: return .idle
        }
    }
}

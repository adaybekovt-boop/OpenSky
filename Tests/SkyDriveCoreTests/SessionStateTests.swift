import Foundation
import Testing
@testable import SkyDriveCore

@Suite("Session state machine")
struct SessionStateTests {
    private func run(_ events: [SessionEvent], from m: SessionMachine = SessionMachine()) -> SessionMachine {
        var m = m
        for e in events { m.send(e) }
        return m
    }

    @Test("a spoken command: listening, routing, thinking, acting, done — the call stays on")
    func voicePath() {
        var m = SessionMachine()
        #expect(m.send(.micRequested(.handsFree)) && m.state == .startingMic(.handsFree) && m.callActive && m.isStartingMic)
        #expect(m.send(.micStarted) && m.state == .listening(.handsFree) && m.isListening)
        #expect(m.send(.phraseHeard) && m.state == .routing && !m.isListening)
        #expect(m.send(.engine(.thinking)) && m.agentPhase == .thinking)
        #expect(m.send(.engine(.acting)) && m.agentPhase == .acting)
        #expect(m.send(.runFinished(error: nil)) && m.state == .idle && m.callActive)
    }

    @Test("a question: the microphone opens for the answer, the answer goes back to acting")
    func confirmation() {
        var m = run([.commandSubmitted, .engine(.acting), .engine(.awaitingConfirmation)])
        #expect(m.state == .awaitingConfirmation(listening: false) && m.agentPhase == .awaitingConfirmation && !m.isListening)
        #expect(m.send(.micRequested(.once)) && m.state == .awaitingConfirmation(listening: true) && m.isListening)
        #expect(m.send(.micStarted) && m.state == .awaitingConfirmation(listening: true))
        #expect(m.send(.answerHeard) && m.state == .executing(thinking: false) && !m.isListening)
        #expect(m.send(.runFinished(error: nil)) && m.state == .idle)
        // Answered by the button: the engine acts again and the microphone for the answer is closed.
        var b = run([.commandSubmitted, .engine(.awaitingConfirmation), .micRequested(.once), .micStarted])
        #expect(b.send(.engine(.acting)) && b.state == .executing(thinking: false))
        // A new command spoken instead of an answer closes the question.
        var c = run([.commandSubmitted, .engine(.awaitingConfirmation), .micRequested(.once), .micStarted])
        #expect(c.send(.phraseHeard) && c.state == .routing)
    }

    @Test("impossible transitions are refused and change nothing")
    func impossible() {
        let idle = SessionMachine()
        for e: SessionEvent in [.micStarted, .phraseHeard, .answerHeard, .runFinished(error: nil), .stopped, .captureEnded,
                                .engine(.acting), .engine(.thinking), .engine(.awaitingConfirmation), .engine(.idle), .stopRequested, .micClosed] {
            #expect(SessionMachine.reduce(idle, e) == nil, "\(e) from idle")
        }
        let listening = run([.micRequested(.once), .micStarted])
        for e: SessionEvent in [.engine(.acting), .engine(.thinking), .answerHeard, .runFinished(error: "x"), .micStarted, .stopped] {
            #expect(SessionMachine.reduce(listening, e) == nil, "\(e) while listening")
        }
        let executing = run([.commandSubmitted, .engine(.acting)])
        for e: SessionEvent in [.micStarted, .phraseHeard, .answerHeard, .stopped, .engine(.idle), .captureEnded] {
            #expect(SessionMachine.reduce(executing, e) == nil, "\(e) while executing")
        }
        let asking = run([.commandSubmitted, .engine(.awaitingConfirmation)])
        #expect(SessionMachine.reduce(asking, .engine(.awaitingConfirmation)) == nil)
        #expect(SessionMachine.reduce(asking, .micStarted) == nil)
        let stopping = run([.commandSubmitted, .stopRequested])
        #expect(stopping.state == .stopping && SessionMachine.reduce(stopping, .micRequested(.handsFree)) == nil)
    }

    @Test("no spinner outlives its run: late engine events after the end change nothing")
    func lateEvents() {
        var m = run([.commandSubmitted, .engine(.thinking), .runFinished(error: nil)])
        #expect(m.state == .idle)
        #expect(!m.send(.engine(.acting)) && !m.send(.engine(.awaitingConfirmation)) && m.state == .idle && m.agentPhase == .idle)
    }

    @Test("a broken microphone ends the call and shows the error; a failed run shows it too")
    func failures() {
        let m = run([.micRequested(.handsFree), .micStarted, .micFailed("Ошибка VAD")])
        #expect(m.state == .error("Ошибка VAD") && !m.callActive && !m.isListening)
        let f = run([.commandSubmitted, .runFinished(error: "Не получилось")])
        #expect(f.state == .error("Не получилось"))
        #expect(run([.micRequested(.once)], from: f).state == .startingMic(.once))
        let a = run([.commandSubmitted, .engine(.awaitingConfirmation), .micRequested(.once), .micFailed("нет микрофона")])
        #expect(a.state == .awaitingConfirmation(listening: false))       // the question stays; only the microphone is gone
    }

    @Test("«Стоп» ends the task, not the call; outside a call the microphone closes")
    func stop() {
        let call = run([.micRequested(.handsFree), .micStarted, .stopRequested])
        #expect(call.state == .listening(.handsFree) && call.callActive)
        let once = run([.micRequested(.once), .micStarted, .stopRequested])
        #expect(once.state == .idle)
        var running = run([.commandSubmitted, .engine(.acting)])
        #expect(running.send(.stopRequested) && running.state == .stopping)
        #expect(running.send(.stopped) && running.state == .idle)
    }

    @Test("closing the input ends the call; a silent capture keeps it")
    func closing() {
        let closed = run([.micRequested(.handsFree), .micStarted, .micClosed])
        #expect(closed.state == .idle && !closed.callActive)
        let silent = run([.micRequested(.handsFree), .micStarted, .captureEnded])
        #expect(silent.state == .idle && silent.callActive)
        // A typed command while listening takes over.
        #expect(run([.micRequested(.once), .micStarted, .commandSubmitted]).state == .routing)
        // Push-to-talk never leaves a call behind.
        #expect(!run([.micRequested(.handsFree), .micStarted, .captureEnded, .micRequested(.pushToTalk)]).callActive)
    }

    @Test("a random walk never breaks the invariants")
    func invariants() {
        let all: [SessionEvent] = [
            .micRequested(.handsFree), .micRequested(.pushToTalk), .micRequested(.once), .micStarted, .micFailed("e"), .micClosed,
            .phraseHeard, .captureEnded, .commandSubmitted, .engine(.thinking), .engine(.acting), .engine(.awaitingConfirmation),
            .engine(.idle), .engine(.listening), .answerHeard, .runFinished(error: nil), .runFinished(error: "x"), .stopRequested, .stopped,
        ]
        // A fixed seed and plain checks in the loop: cheap and the same on every run (no expectation per step).
        var seed: UInt64 = 0x5EED
        func next() -> Int { seed = seed &* 6364136223846793005 &+ 1442695040888963407; return Int(seed >> 33) }
        var m = SessionMachine()
        var problems: [String] = []
        for _ in 0..<3_000 {
            let e = all[next() % all.count]
            let before = m
            let accepted = m.send(e)
            if !accepted, m != before { problems.append("refused \(e) changed the state") }
            if m.isListening && m.isStartingMic { problems.append("listening and starting at once") }
            switch m.agentPhase {
            case .thinking, .acting: if case .executing = m.state {} else { problems.append("phase \(m.agentPhase) in \(m.state)") }
            case .awaitingConfirmation: if case .awaitingConfirmation = m.state {} else { problems.append("question in \(m.state)") }
            case .idle, .listening: if case .executing = m.state { problems.append("executing shown as idle") }
            }
            if case .idle = before.state, case .engine = e, m.state != .idle { problems.append("engine event moved idle") }
            if problems.count > 5 { break }
        }
        #expect(problems.isEmpty, "\(problems)")
    }
}

@Suite("Status line in plain words")
struct StatusLineTests {
    private func trace(_ status: TraceStatus, summary: String? = nil, error: String? = nil, input: String = "x") -> CommandTrace {
        CommandTrace(inputText: input, status: status, outputSummary: summary, errorMessage: error)
    }

    @Test("success says what happened, never timings")
    func success() {
        #expect(StatusLine.text(for: trace(.succeeded, summary: "Громкость 30%")) == "Громкость 30%")
        #expect(StatusLine.text(for: trace(.succeeded)) == "Готово")
        #expect(StatusLine.text(for: trace(.succeeded, summary: String(repeating: "a", count: 200))) == "Готово")
    }

    @Test("a miss offers two phrases close to what was said")
    func miss() {
        let t = trace(.failed, error: "Не понял команду «сделай погромче музыку». Подключите модель — тогда разберу.", input: "сделай погромче музыку")
        let line = StatusLine.text(for: t)
        #expect(line.hasPrefix("Не понял — попробуйте так: ") && line.contains("«громкость 30»"))
        #expect(StatusLine.suggestions(for: "абракадабра").count == 2)
        #expect(StatusLine.suggestions(for: "закрой вкладку").first == "закрой вкладки про YouTube")
    }

    @Test("stops, declines and failures in plain words")
    func others() {
        #expect(StatusLine.text(for: trace(.cancelled, summary: "Не подтверждено: Отправить")) == "Не стал: вы не подтвердили")
        #expect(StatusLine.text(for: trace(.cancelled, summary: "Команда отменена")) == "Отменено")
        #expect(StatusLine.text(for: trace(.cancelled)) == "Остановлено")
        #expect(StatusLine.text(for: trace(.requiresConfirmation, summary: "Отправить")) == "Нужно ваше «да»: Отправить")
        #expect(StatusLine.text(for: trace(.failed, error: "Не удалось выполнить действие: keys.click_at @12 [итого 812 мс]")).contains("@12") == false)
    }
}

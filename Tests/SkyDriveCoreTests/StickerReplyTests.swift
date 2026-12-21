import Foundation
import Testing
@testable import SkyDriveCore

private final class Tape: AgentEventSink, @unchecked Sendable {
    private let lock = NSLock()
    private var _all: [AgentEvent] = []
    var all: [AgentEvent] { lock.withLock { _all } }
    func emit(_ event: AgentEvent) { lock.withLock { _all.append(event) } }
    var stickers: [(String, CGRect?)] { all.compactMap { if case .sticker(let t, let n) = $0 { return (t, n) } else { return nil } } }
    var notes: [String] { all.compactMap { if case .reply(let t) = $0 { return t } else { return nil } } }
}

private func call(_ id: String, _ name: String, _ json: String) -> ModelEvent {
    .toolCall(ToolCall(id: id, name: name, input: JSONValue.parse(json)!))
}

/// The weather widget and a button that has no accessible action, with their places on screen.
private let weatherFrame = CGRect(x: 900, y: 120, width: 260, height: 140)
private func window() -> MockSnapshotEngine {
    MockSnapshotEngine(elements: [
        SnapshotElement(ref: 1, axRole: "AXGroup", russianRole: "группа", title: "Погода: −12°, снег", frame: weatherFrame),
        SnapshotElement(ref: 2, axRole: "AXButton", russianRole: "кнопка", title: "Оплатить", frame: CGRect(x: 600, y: 820, width: 120, height: 36)),
    ])
}

private func run(_ events: [ModelEvent], text: String) async -> (Tape, ExecutionOutcome) { await run([events], text: text) }

private func run(_ turns: [[ModelEvent]], text: String) async -> (Tape, ExecutionOutcome) {
    let mock = window()
    _ = try? mock.captureActiveWindow(maxElements: 300)
    let tape = Tape()
    let engine = ExecutionEngine(axHand: AccessibilityHand(snapshotEngine: mock), traceRecorder: TraceRecorder(logFileURL: nil), registry: OpRegistry(handlers: []))
    await engine.configure(events: .some(tape))
    let agent = ModelAgent(provider: StubProvider(turns: turns.map { .init(events: $0) }), engine: engine, catalog: AppCatalog(entries: []),
                           library: CommandLibrary(commands: [], tables: .empty, knownOps: nil), speed: .fast)
    let outcome = await agent.run(text: text)
    return (tape, outcome)
}

@Suite("The agent's answer is a sticker that stays")
struct StickerReplyTests {
    @Test func incompleteOutputNeverReportsSuccess() async {
        for events: [ModelEvent] in [[.finished(.endTurn, ModelUsage())],
                                     [.textDelta("Сдела"), .finished(.maxTokens, ModelUsage())]] {
            let (tape, outcome) = await run(events, text: "Напиши ответ")
            #expect(outcome.trace.status == .failed)
            #expect(tape.notes.isEmpty && tape.stickers.isEmpty)
        }
    }

    @Test func explanationCannotActEvenIfProviderIgnoresAvailableTools() async {
        let turns: [[ModelEvent]] = [
            [call("oops", "open_url", #"{"url":"https://example.org"}"#), .finished(.toolUse, ModelUsage())],
            [call("ok", "reply", #"{"text":"Нажми ⌘T"}"#), .finished(.toolUse, ModelUsage())]
        ]
        let (_, result) = await run(turns, text: "Объясни как открыть новую вкладку")
        #expect(result.reply == "Нажми ⌘T")
        #expect(result.plan?.steps.count == 1)
    }

    @Test func repeatedInvalidToolsStopEarly() async {
        let turns: [[ModelEvent]] = (1...5).map { [call("id\($0)", "no_such_tool", "{}"), .finished(.toolUse, ModelUsage())] }
        let (_, outcome) = await run(turns, text: "Сделай")
        #expect(outcome.trace.status == .failed && outcome.trace.modelCalls == 2)
    }


    @Test("«оцени погоду, одеваться тепло?» — the answer sticks next to the weather, not as a note that fades")
    func answerNextToTheWeather() async {
        let (tape, outcome) = await run([call("r", "reply", #"{"text":"Сегодня −12° и снег: надень пуховик.","ref":"@1"}"#),
                                         .finished(.endTurn, ModelUsage())], text: "оцени погоду, мне одеваться тепло?")
        #expect(outcome.trace.status == .succeeded)
        #expect(tape.stickers.count == 1 && tape.notes.isEmpty)
        #expect(tape.stickers.first?.0 == "Сегодня −12° и снег: надень пуховик.")
        #expect(tape.stickers.first?.1 == weatherFrame)
        #expect(outcome.reply == "Сегодня −12° и снег: надень пуховик.")
    }

    @Test("without a ref the answer still stays, under the island")
    func answerUnderTheIsland() async {
        let (tape, _) = await run([call("r", "reply", #"{"text":"Привет!"}"#), .finished(.endTurn, ModelUsage())], text: "привет")
        #expect(tape.stickers.count == 1 && tape.stickers.first?.1 == nil && tape.notes.isEmpty)
    }

    @Test("«Отправил» said with the send itself is dropped when the send fails: no sticker claims it")
    func noFalseClaim() async {
        let (tape, _) = await run([call("c", "click_element", #"{"query":"Купить сейчас"}"#),
                                   call("r", "reply", #"{"text":"Готово, купил."}"#), .finished(.endTurn, ModelUsage())], text: "купи")
        #expect(tape.stickers.isEmpty)
    }

    @Test("a written text (an artifact) stays a note: a sticker would cut it")
    func artifactIsANote() async {
        let (tape, _) = await run([call("r", "reply", #"{"text":"Вот промпт","artifact":"Длинный промпт для генерации трека…"}"#),
                                   .finished(.endTurn, ModelUsage())], text: "напиши промпт")
        #expect(tape.stickers.isEmpty && tape.notes.count == 1)
    }

    @Test("a protected control gets a local handoff only at the actual requested button")
    func cannotPressSticksAtTheButton() async {
        let (tape, outcome) = await run([
            call("c", "click_element", #"{"query":"Оплатить"}"#),
            call("r", "reply", #"{"text":"Готово, оплачено"}"#), .finished(.endTurn, ModelUsage())
        ], text: "нажми Оплатить")
        #expect(outcome.trace.status == .failed && outcome.reply == nil)
        #expect(tape.stickers.count == 1 && tape.stickers.first?.0 == InputPolicy.human)
        #expect(tape.stickers.first?.1 == CGRect(x: 600, y: 820, width: 120, height: 36))
    }

    @Test("a guessed alternate payment control must not be highlighted")
    func noRetargetedHandoff() async {
        let (tape, outcome) = await run([
            [call("c", "click_element", #"{"query":"Купить сейчас"}"#), .finished(.toolUse, ModelUsage())],
            [call("r", "reply", #"{"text":"Не могу нажать «Оплатить»: нажмите её сами.","name":"Оплатить"}"#), .finished(.endTurn, ModelUsage())],
        ], text: "нажми купить сейчас")
        #expect(outcome.trace.status != .succeeded)
        #expect(outcome.reply == nil && tape.stickers.isEmpty && tape.notes.isEmpty)
    }
}

@Suite("An open question is not closed by noise")
struct StrayHearingTests {
    @Test("what the recogniser makes of noise does not answer; a clear «да» / «нет» or a real command does")
    func strayHearing() async {
        for noise in ["Yeah, yeah.", "No remote.", "Uh uh", "No key.", "ммм", "ну", "э ну", "yes", "Yeah"] {
            #expect(YesNo.isStrayHearing(noise), "\(noise)")
        }
        for real in ["да", "нет", "не надо", "открой сафари и найди погоду", "громче", "открой почту", "OK", "Окей", "No", "cancel"] {
            #expect(!YesNo.isStrayHearing(real), "\(real)")
        }
        // With no question open, noise is dropped but a real English command is not.
        for noise in ["Yeah, yeah.", "No remote.", "Uh uh", "No key.", "Thank you."] { #expect(YesNo.isNoiseHearing(noise), "\(noise)") }
        for real in ["Open Safari", "открой почту", "ну давай", "Play the next song"] { #expect(!YesNo.isNoiseHearing(real), "\(real)") }
        // Typed English still answers; «No remote.» is not a no.
        #expect(YesNo.parse("No remote.") == nil)
        #expect(YesNo.parse("no") == false && YesNo.parse("yes") == true)

        let broker = ConfirmationBroker(timeout: 5)
        async let decision = broker.confirm(ConfirmationRequest(action: "Отправить текст"))
        for _ in 0..<100 where broker.pending == nil { try? await Task.sleep(for: .milliseconds(10)) }
        #expect(broker.handleSpoken("No remote.", spoken: true) == true)
        #expect(broker.handleSpoken("Yeah, yeah.", spoken: true) == true)       // never a «да» from noise
        #expect(broker.pending != nil)
        #expect(broker.handleSpoken("да", spoken: true) == true)
        #expect(await decision == true)

        async let second = broker.confirm(ConfirmationRequest(action: "Отправить текст"))
        for _ in 0..<100 where broker.pending == nil { try? await Task.sleep(for: .milliseconds(10)) }
        #expect(broker.handleSpoken("открой сафари и найди погоду", spoken: true) == false)   // a new command: «нет», and it runs
        #expect(await second == false)
    }
}

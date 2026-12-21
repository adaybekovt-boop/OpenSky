import Foundation
import Testing
import SkyDriveCore
@testable import SkyDriveUI

@MainActor private final class SinkDouble: CueSink {
    var played: [SoundCue] = []
    var silenced = 0
    func play(_ cue: SoundCue) { played.append(cue) }
    func stopAll() { silenced += 1 }
}

@MainActor private final class ClockDouble: CueScheduler {
    private var now: TimeInterval = 0
    private var queue: [(due: TimeInterval, id: Int, work: @MainActor () -> Void)] = []
    private var next = 0

    func after(_ delay: TimeInterval, _ work: @escaping @MainActor () -> Void) -> @MainActor () -> Void {
        next += 1
        let id = next
        queue.append((now + delay, id, work))
        return { [weak self] in self?.queue.removeAll { $0.id == id } }
    }

    func advance(_ seconds: TimeInterval) {
        now += seconds
        let due = queue.filter { $0.due <= now }
        queue.removeAll { $0.due <= now }
        for item in due { item.work() }
    }
}

@MainActor private struct Rig {
    let sink = SinkDouble()
    let clock = ClockDouble()
    let sounds: SoundDirector
    let model: InteractionModel
    init() {
        sounds = SoundDirector(sink: sink, scheduler: clock)
        model = InteractionModel(sounds: sounds)
    }
}

private func opened(_ app: String = "Brave") -> RunFacts {
    RunFacts(status: .succeeded, planned: ["app.open"],
             results: [StepFact(summary: "Открыт \(app)", observed: true)], summary: "Открыт \(app)")
}

@Suite("UX: one command from start to finish")
@MainActor struct UXRunTests {
    private let start = Date(timeIntervalSince1970: 1_000)

    @Test("The same trace reported twice sounds once")
    func duplicateTrace() {
        let rig = Rig()
        let ticket = rig.model.submit(voice: false, at: start)
        let trace = UUID()
        #expect(rig.model.complete(ticket, trace: trace, facts: opened())?.kind == .done)
        _ = rig.model.complete(ticket, trace: trace, facts: opened())
        rig.clock.advance(1)
        #expect(rig.sink.played == [.done])
    }

    @Test("Stop, then the old run reports success: nothing is shown or heard, and the next command is clean")
    func stopThenLateSuccess() {
        let rig = Rig()
        let old = rig.model.submit(voice: false, at: start)
        rig.model.stop(at: start + 1)
        #expect(rig.model.complete(old, trace: UUID(), facts: opened()) == nil)
        #expect(rig.model.result == .stoppedByUser)
        #expect(!rig.model.gate.admits(.run))
        #expect(rig.model.gate.admits(.timer))
        #expect(rig.model.gate.admits(.cleanup))

        let new = rig.model.submit(voice: false, at: start + 1.1)
        rig.model.openEvents(for: old)          // the old run cannot reopen the screen
        #expect(!rig.model.gate.admits(.run))
        rig.model.openEvents(for: new)
        #expect(rig.model.gate.admits(.run))
        #expect(rig.model.result == nil)
        #expect(rig.model.complete(new, trace: UUID(), facts: opened("Safari"))?.title == "Открыт Safari")
        rig.clock.advance(1)
        #expect(rig.sink.played == [.done])
    }

    @Test("A spoken outcome that arrives after Stop is history only")
    func voiceAfterStop() {
        let rig = Rig()
        _ = rig.model.submit(voice: true, at: start)
        rig.model.stop(at: start + 0.05)
        #expect(rig.model.completeVoice(textReady: start - 0.01, trace: UUID(), facts: opened()) == nil)
        rig.clock.advance(1)
        #expect(rig.sink.played.isEmpty)
    }

    @Test("A newer command wins over the older one, spoken or typed")
    func superseded() {
        let rig = Rig()
        _ = rig.model.submit(voice: true, at: start)
        let typed = rig.model.submit(voice: false, at: start + 2)
        #expect(rig.model.completeVoice(textReady: start - 0.01, trace: UUID(), facts: opened()) == nil)
        #expect(rig.model.complete(typed, trace: UUID(), facts: opened()) != nil)

        _ = rig.model.submit(voice: true, at: start + 10)
        _ = rig.model.submit(voice: true, at: start + 14)
        #expect(rig.model.completeVoice(textReady: start + 9.99, trace: UUID(), facts: opened()) == nil)
        #expect(rig.model.completeVoice(textReady: start + 13.99, trace: UUID(), facts: opened()) != nil)
    }

    @Test("A spoken command whose run never started does not shift the next one")
    func orphanedTicket() {
        let rig = Rig()
        _ = rig.model.submit(voice: true, at: start)        // dropped by the controller, no outcome
        _ = rig.model.submit(voice: true, at: start + 5)
        #expect(rig.model.completeVoice(textReady: start + 4.99, trace: UUID(), facts: opened()) != nil)
    }

    @Test("A second trace of one run belongs to it, not to a newer command")
    func retryTrace() {
        let alone = Rig()
        _ = alone.model.submit(voice: true, at: start)
        #expect(alone.model.completeVoice(textReady: start + 4, trace: UUID(), facts: opened()) != nil)

        for newerIsVoice in [false, true] {
            let rig = Rig()
            _ = rig.model.submit(voice: true, at: start)
            _ = rig.model.submit(voice: newerIsVoice, at: start + 8)
            #expect(rig.model.completeVoice(textReady: start + 4, trace: UUID(), facts: opened()) == nil)
        }
    }

    @Test("A «да» counts only for the question still waiting")
    func oneQuestion() {
        var binding = QuestionBinding<String>()
        let first = binding.present("Удалить 3 файла")
        #expect(first.isNew)
        #expect(!binding.present("Удалить 3 файла").isNew)
        #expect(binding.mayAnswer(id: first.id, pending: "Удалить 3 файла"))
        #expect(!binding.mayAnswer(id: first.id, pending: "Отправить письмо"))
        #expect(!binding.mayAnswer(id: first.id, pending: nil))
        let second = binding.present("Отправить письмо")
        #expect(!binding.mayAnswer(id: first.id, pending: "Отправить письмо"))
        #expect(binding.mayAnswer(id: second.id, pending: "Отправить письмо"))
        binding.resolve()
        #expect(!binding.mayAnswer(id: second.id, pending: "Отправить письмо"))
    }
}

@Suite("UX: sound policy")
@MainActor struct UXSoundTests {
    @Test("A fast command gets one cue, a slow one a tick and then the result")
    func coalescing() {
        let fast = Rig()
        fast.sounds.accepted(run: 1)
        fast.clock.advance(0.05)
        fast.sounds.finished(trace: UUID(), cue: .done)
        fast.clock.advance(1)
        #expect(fast.sink.played == [.done])

        let slow = Rig()
        slow.sounds.accepted(run: 1)
        slow.sounds.accepted(run: 1)
        slow.clock.advance(0.5)
        slow.sounds.finished(trace: UUID(), cue: .error)
        #expect(slow.sink.played == [.heard, .error])
    }

    @Test("One cue per question; cancellation is silent")
    func questionsAndCancel() {
        let rig = Rig()
        rig.sounds.question(id: 7)
        rig.sounds.question(id: 7)
        rig.sounds.accepted(run: 1)
        rig.sounds.cancelPending()
        rig.clock.advance(1)
        #expect(rig.sink.played == [.question])
    }

    @Test("Typing is silent; a silent re-arm in a call adds nothing over the open microphone")
    func microphone() {
        let rig = Rig()
        _ = rig.model.submit(voice: false, at: Date())
        rig.clock.advance(1)
        #expect(rig.sink.played.isEmpty)

        var call = true, capturing = false
        rig.sounds.callActive = { call }
        rig.sounds.micCapturing = { capturing }
        rig.sounds.finished(trace: UUID(), cue: .done)
        rig.sounds.sticker()
        #expect(rig.sink.played.isEmpty)
        rig.sounds.question(id: 1)
        #expect(rig.sink.played == [.question])
        call = false
        capturing = true
        rig.sounds.finished(trace: UUID(), cue: .error)
        #expect(rig.sink.played == [.question])
    }

    @Test("Mute stops what is playing and what is waiting, at once")
    func mute() {
        let rig = Rig()
        var enabled = true
        rig.sounds.isEnabled = { enabled }
        rig.sounds.accepted(run: 1)
        enabled = false
        rig.sounds.muteChanged()
        rig.clock.advance(1)
        rig.sounds.finished(trace: UUID(), cue: .done)
        rig.sounds.preview(.done)
        #expect(rig.sink.played.isEmpty)
        #expect(rig.sink.silenced == 1)
        enabled = true
        rig.sounds.preview(.question)
        #expect(rig.sink.played == [.question])
    }

    @Test("Cue names match the bundled files")
    func names() {
        #expect(Set(SoundCue.allCases.map(\.rawValue)) == ["call_start", "call_end", "heard", "done", "error", "question", "sticker"])
    }
}

@Suite("UX: what the result may claim")
struct UXResultTests {
    @Test("An opened app is done; a click or typed text is not verified and does not sound like success")
    func verification() {
        #expect(ResultPresentation.make(opened()).cue == .done)

        let click = ResultPresentation.make(RunFacts(
            status: .succeeded, planned: ["url.open", "ax.click_name"],
            results: [StepFact(summary: "Открыт YouTube"), StepFact(summary: "Нажато @12 ссылка «Второе видео» (34 ms)")]))
        #expect(click.kind == .unverified)
        #expect(click.cue == nil)
        #expect(click.title == "Результат не проверен")
        #expect(click.detail?.contains("Нажато ссылка «Второе видео»") == true)
        #expect(click.detail?.contains("ms") == false)

        let paste = ResultPresentation.make(RunFacts(
            status: .succeeded, planned: ["text.paste"],
            results: [StepFact(summary: "Вставлено, но не отправлено", confirmed: false, keyEvents: true)]))
        #expect(paste.kind == .unverified)
        #expect(paste.title == "Не проверено: вставлено, но не отправлено")
    }

    @Test("Dry run, answer and draft are told apart")
    func kinds() {
        let preview = ResultPresentation.make(RunFacts(
            status: .succeeded, planned: ["app.quit"], results: [],
            summary: "Пробный запуск: 1. Закрыть Brave (нужно «да»)"))
        #expect(preview.kind == .preview)
        #expect(preview.cue == nil)
        #expect(preview.detail == "1. Закрыть Brave (нужно «да»)")

        let answer = ResultPresentation.make(RunFacts(
            status: .succeeded, planned: ["calc.eval"], results: [StepFact(summary: "= 42")], reply: "42"))
        #expect(answer.kind == .answer)
        #expect(answer.title == "42")
        #expect(answer.cue == nil)

        let long = ResultPresentation.make(RunFacts(
            status: .succeeded, planned: ["reply"], results: [], reply: "Первая строка.\nВторая строка."))
        #expect(long.title == "Ответ готов")
        #expect(long.detail == "Первая строка.\nВторая строка.")

        let draft = ResultPresentation.make(RunFacts(
            status: .succeeded, planned: ["mail.compose"], results: [StepFact(summary: "Новое письмо", observed: true)]))
        #expect(draft.kind == .draft)
        #expect(draft.title == "Черновик готов")
        #expect(draft.detail?.hasPrefix("Ничего не отправлено.") == true)
    }

    @Test("A partial run, a refusal and a failure never claim success")
    func failures() {
        let partial = ResultPresentation.make(RunFacts(
            status: .failed, planned: ["app.open", "ax.click_name"], results: [StepFact(summary: "Открыт Brave")],
            statusText: "Элемент не найден"))
        #expect(partial.kind == .partial)
        #expect(partial.cue == .error)

        let declined = ResultPresentation.make(RunFacts(
            status: .cancelled, planned: ["fs.trash_named"], results: [], summary: "Не подтверждено: Удалить",
            statusText: "Не стал: вы не подтвердили"))
        #expect(declined.kind == .declined)
        #expect(declined.cue == nil)

        let failed = ResultPresentation.make(RunFacts(status: .failed, planned: [], results: [], statusText: "Не понял команду"))
        #expect(failed.kind == .failed)
        #expect(failed.title == "Не понял команду")
    }
}

@Suite("UX: the mascot")
struct UXCursorAimTests {
    @Test("On a control the tip sits low on the right edge, clear of the label; a large area is aimed in the middle")
    func aim() {
        let button = CGRect(x: 100, y: 200, width: 160, height: 40)
        let point = CursorAim.point(in: button)
        #expect(button.contains(point))
        #expect(point.x > button.midX + button.width / 4 && point.y > button.midY + button.height / 4)
        let window = CGRect(x: 0, y: 0, width: 900, height: 600)
        #expect(CursorAim.point(in: window) == CGPoint(x: 450, y: 300))
    }
}

@Suite("UX: the island")
struct UXIslandTests {
    @Test("Every busy state has Stop and a status; typing stays possible when the microphone is lost")
    func states() {
        let busy: [SessionState] = [.routing, .executing(thinking: true), .executing(thinking: false),
                                    .awaitingConfirmation(listening: false), .awaitingConfirmation(listening: true), .stopping]
        for state in busy {
            let island = IslandContent.make(session: state)
            #expect(island.showsStop)
            #expect(!island.showsField)
            #expect(!island.status.isEmpty)
        }
        let lost = IslandContent.make(session: .error("Нет доступа к микрофону. Разрешите его в Системных настройках."))
        #expect(lost.showsField)
        #expect(!lost.showsStop)
        #expect(lost.status == "Нет доступа к микрофону")
        #expect(IslandContent.make(session: .idle).status == IslandContent.ready)
        // The mic may be open for the next phrase while the engine still works: «Стоп» stays.
        for state in [SessionState.idle, .startingMic(.once), .listening(.once), .listening(.pushToTalk)] {
            #expect(IslandContent.make(session: state, engineBusy: true).showsStop)
            #expect(!IslandContent.make(session: state).showsStop)
        }
    }

    @Test("Progress names the current step, and an unverified result is neither done nor failed")
    func progressAndResult() {
        let running = IslandContent.make(session: .executing(thinking: false), stepCaption: "Открываю Brave", stepIndex: 1, stepTotal: 4)
        #expect(running.status == "Открываю Brave")
        #expect(running.step == "2/4")
        let shown = IslandContent.make(session: .idle, result: ResultPresentation(kind: .unverified, title: "Результат не проверен"))
        #expect(shown.status == "Результат не проверен")
        #expect(shown.tone == .neutral)
        #expect(shown.mood == .idle)
    }

    @Test("Nothing loops at rest, and nothing moves with Reduce Motion")
    func motion() {
        #expect(!Motion.loops(.idle, reduced: false))
        #expect(!Motion.loops(.done, reduced: false))
        #expect(Motion.loops(.working, reduced: false))
        for mood: OrbMood in [.idle, .listening, .thinking, .working, .slow, .waiting, .error, .done] {
            #expect(!Motion.loops(mood, reduced: true))
            #expect(!Motion.gestures(mood, reduced: true))
        }
        #expect(Motion.transition(reduced: true) == 0)
        #expect((0.12...0.22).contains(Motion.transition(reduced: false)))
    }
}

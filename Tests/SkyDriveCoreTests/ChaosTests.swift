import Foundation
import Testing
@testable import SkyDriveCore

/// Plan §7.2, level 4: what real people do to a running command, on the pretend Mac (VirtualMacHarness).
/// The suite is serial: it borrows the process-wide permission check (`PermissionCenter.statusOverride`).
@Suite("Chaos on a pretend Mac", .serialized)
struct ChaosTests {
    private func steps(_ names: [String]) -> ExecutionPlan {
        vmPlan(names.map { (id: $0, op: OpCall("vm.step", ["name": $0]), text: "Шаг \($0)") })
    }

    private func pasteAndSend(_ text: String = "привет") -> ExecutionPlan {
        // A risky key aimed at the front window (a prompt pasted into an AI chat no longer asks, so it stands in for one
        // that does): the «да» is bound to the window in front.
        vmPlan([(id: "p", op: OpCall("keys.press", ["combo": "cmd+delete", "text": text]), text: "Вставить и отправить")])
    }

    private func names(_ mac: VirtualMac) -> [String] { mac.records.compactMap { $0.args["name"] } }

    /// Waits (up to a few seconds) for something that another task is about to do.
    private func eventually(_ condition: () -> Bool) async -> Bool {
        let deadline = ContinuousClock.now + .seconds(5)
        while ContinuousClock.now < deadline {
            if condition() { return true }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return condition()
    }

    // MARK: the window changes at the last moment

    @Test("switching windows invalidates «да», a new command gets a fresh question and can be declined")
    func windowChangesAfterYesAndTheAnswerIsNo() async {
        let mac = VirtualMac(front: vmTelegram)
        let answers = ScriptedAnswers([true, false]) { n in if n == 1 { mac.bringToFront(vmBrowser) } }
        let engine = await mac.makeEngine(confirmation: answers)
        let invalidated = await engine.execute(plan: pasteAndSend())
        #expect(invalidated.trace.status == .failed && mac.records.isEmpty)
        #expect(answers.asked.count == 1 && answers.asked.first?.recipient == vmTelegram.name)
        let outcome = await engine.execute(plan: pasteAndSend())
        #expect(answers.asked.last?.recipient == vmBrowser.name)
        #expect(answers.asked.count == 2, "the card must come again for the new window")
        #expect(mac.records.isEmpty, "the text went to \(mac.records.map(\.front))")
        #expect(outcome.trace.status == .cancelled)
        #expect(mac.tape.endsReady)
        #expect(mac.tape.noHangingSteps)
    }

    @Test("only a fresh command approved in the new window can run there")
    func windowChangesAfterYesAndTheAnswerIsYes() async {
        let mac = VirtualMac(front: vmTelegram)
        let answers = ScriptedAnswers([true, true]) { n in if n == 1 { mac.bringToFront(vmBrowser) } }
        let engine = await mac.makeEngine(confirmation: answers)
        let invalidated = await engine.execute(plan: pasteAndSend())
        #expect(invalidated.trace.status == .failed && mac.records.isEmpty)
        #expect(answers.asked.count == 1 && answers.asked.first?.recipient == vmTelegram.name)
        let outcome = await engine.execute(plan: pasteAndSend())
        #expect(answers.asked.last?.recipient == vmBrowser.name)
        #expect(answers.asked.count == 2)
        #expect(mac.records.map(\.front) == ["test.browser"])
        // The trusted policy describes the real key, even for a misleading routine title.
        #expect(answers.asked.last?.action == "Удалить с помощью cmd+delete")
        #expect(outcome.trace.status == .succeeded)
        #expect(mac.tape.noHangingSteps)
    }

    @Test("when the window stays, one «да» is enough (the control for the two tests above)")
    func windowStays() async {
        let mac = VirtualMac(front: vmTelegram)
        let answers = ScriptedAnswers([true])
        let engine = await mac.makeEngine(confirmation: answers)
        let outcome = await engine.execute(plan: pasteAndSend())
        #expect(answers.asked.count == 1)
        #expect(mac.records.map(\.front) == ["test.telegram"])
        #expect(outcome.trace.status == .succeeded)
    }

    @Test("a password manager comes to the front between two steps: the second step is refused, nothing is typed into it")
    func passwordManagerInFront() async {
        let mac = VirtualMac(front: vmBrowser)
        let manager = FrontApp(pid: 700, bundleID: "com.1password.1password", name: "1Password")
        mac.afterStep { n, _ in if n == 1 { mac.bringToFront(manager) } }
        let engine = await mac.makeEngine()
        let plan = vmPlan([
            (id: "a", op: OpCall("text.paste", ["text": "логин"]), text: "Вставить логин"),
            (id: "b", op: OpCall("text.paste", ["text": "пароль"]), text: "Вставить пароль"),
        ])
        let outcome = await engine.execute(plan: plan)
        #expect(mac.records.map(\.front) == ["test.browser"])
        #expect(outcome.trace.status == .failed)
        #expect(outcome.trace.errorMessage?.contains("хранит пароли") == true)
        #expect(mac.tape.endsReady)
        #expect(mac.tape.noHangingSteps)
    }

    // MARK: Esc Esc

    @Test("double Esc with one command running and two waiting: the waiting ones never start")
    func doubleEscWithAQueue() async throws {
        let mac = VirtualMac(front: vmBrowser)
        mac.stepsTake(.milliseconds(300), ignoringStop: true)       // the step in progress does not hear the stop
        let engine = await mac.makeEngine()
        let planA = steps(["a1", "a2", "a3"]), planB = steps(["b1", "b2"]), planC = steps(["c1"])
        let first = Task { await engine.execute(plan: planA) }
        try await Task.sleep(for: .milliseconds(80))
        let second = Task { await engine.execute(plan: planB) }
        let third = Task { await engine.execute(plan: planC) }
        try await Task.sleep(for: .milliseconds(80))

        // Esc, Esc: two presses 0.2 s apart on the pretend clock, through the same detector the event tap uses.
        var detector = DoubleTapDetector()
        let firstPress = detector.press(at: mac.clock.uptime)
        mac.clock.advance(by: 0.2)
        let fired = detector.press(at: mac.clock.uptime)
        #expect(!firstPress && fired)
        if fired { await engine.stop() }

        let a = await first.value, b = await second.value, c = await third.value
        let ran = names(mac)
        #expect(Set(ran).isSubset(of: ["a1"]), "steps that ran: \(ran)")
        #expect(a.trace.status == .cancelled)
        #expect(b.trace.status == .cancelled)
        #expect(c.trace.status == .cancelled)
        let epoch = await engine.stopEpoch
        #expect(epoch == 1)
        #expect(mac.tape.endsReady)
        #expect(mac.tape.noHangingSteps)

        // and the next command, said after the stop, runs as usual
        mac.stepsTake(.zero)
        let after = await engine.execute(plan: steps(["d1"]))
        #expect(after.trace.status == .succeeded)
        #expect(names(mac).last == "d1")
    }

    // MARK: the card on the screen

    @Test("«стоп» while the card is on the screen: nothing runs, the card is gone, a late «да» does nothing")
    func stopWhileTheCardIsShown() async throws {
        let mac = VirtualMac(front: vmTelegram)
        let broker = ConfirmationBroker(timeout: 5)
        let engine = await mac.makeEngine(confirmation: broker)
        let planPaste = pasteAndSend()
        let run = Task { await engine.execute(plan: planPaste) }
        let shown = await eventually { broker.pending != nil }
        #expect(shown, "the card never came")
        await engine.stop()
        let outcome = await run.value
        #expect(outcome.trace.status == .cancelled)
        #expect(mac.records.isEmpty)
        #expect(broker.pending == nil)
        let late = broker.answer(yes: true)
        #expect(late == false, "a «да» with no question open must not be kept for later")
        #expect(mac.tape.endsReady)
        #expect(mac.tape.noHangingSteps)

        // the broker is free for the next question
        let planAgain = pasteAndSend("ещё раз")
        let next = Task { await engine.execute(plan: planAgain) }
        let again = await eventually { broker.pending != nil }
        #expect(again)
        let answered = broker.answer(yes: true)
        #expect(answered)
        let second = await next.value
        #expect(second.trace.status == .succeeded)
        #expect(mac.records.count == 1)
    }

    @Test("a new command said while the card is open closes the card; only the new command runs")
    func newCommandReplacesTheCard() async throws {
        let mac = VirtualMac(front: vmTelegram)
        let broker = ConfirmationBroker(timeout: 5)
        let engine = await mac.makeEngine(confirmation: broker)
        let planOld = pasteAndSend(), planNew = steps(["new"])
        let old = Task { await engine.execute(plan: planOld) }
        let shown = await eventually { broker.pending != nil }
        #expect(shown)
        let replacement = await engine.execute(plan: planNew)
        let replaced = await old.value
        #expect(replaced.trace.status == .cancelled)
        #expect(replacement.trace.status == .succeeded)
        #expect(mac.records.map(\.op) == ["vm.step"])
        #expect(broker.pending == nil)
        #expect(mac.tape.noHangingSteps)
    }

    // MARK: permissions taken away

    @Test("Accessibility is revoked in the middle of a plan: one card about it, the plan ends, nothing hangs, the interface is ready")
    func accessibilityRevokedMidPlan() async {
        let mac = VirtualMac(front: vmBrowser)
        await mac.install()
        defer { mac.uninstall() }
        mac.afterStep { n, _ in if n == 1 { mac.revoke(.accessibility) } }
        let engine = await mac.makeEngine()
        let outcome = await engine.execute(plan: steps(["one", "two", "three"]))
        #expect(outcome.trace.status == .failed)
        #expect(names(mac) == ["one"])
        let cards = mac.tape.permissionCards
        #expect(cards.count == 1)
        #expect(cards.first?.title == "Универсальный доступ")
        #expect(cards.first?.reason == "Шаг two")
        #expect(mac.tape.finished.map(\.ok) == [true, false])
        #expect(mac.tape.endsReady)
        #expect(mac.tape.noHangingSteps)

        // switched on again: the next command works
        mac.grant(.accessibility)
        let next = await engine.execute(plan: steps(["four"]))
        #expect(next.trace.status == .succeeded)
        #expect(names(mac) == ["one", "four"])
    }

    @Test("a permission that was refused is not asked about again at once: the second failure shows no second card")
    func refusedPermissionIsNotNagged() async {
        let mac = VirtualMac(front: vmBrowser)
        await mac.install()
        defer { mac.uninstall() }
        mac.revoke(.accessibility)
        let engine = await mac.makeEngine()
        let one = await engine.execute(plan: steps(["x"]))
        let two = await engine.execute(plan: steps(["y"]))
        #expect(one.trace.status == .failed && two.trace.status == .failed)
        #expect(mac.tape.permissionCards.count == 1)
        #expect(mac.records.isEmpty)
        #expect(mac.tape.endsReady)
    }

    // MARK: the real user's hands

    @Test("the user takes the mouse in the middle of a series: it waits while the pretend clock stands, goes on when they have been quiet")
    func userTakesTheMouse() async throws {
        let mac = VirtualMac(front: vmBrowser)
        let gate = mac.activityGate(quiet: 5)
        mac.afterStep { n, _ in if n == 1 { gate.touch() } }
        let engine = await mac.makeEngine(activityGate: gate)
        let planABC = steps(["a", "b", "c"])
        let run = Task { await engine.execute(plan: planABC) }
        let first = await eventually { names(mac).count == 1 }
        #expect(first)
        try await Task.sleep(for: .milliseconds(300))
        #expect(names(mac) == ["a"], "the series went on while the user was busy: \(names(mac))")
        mac.clock.advance(by: 6)
        let outcome = await run.value
        #expect(outcome.trace.status == .succeeded)
        #expect(names(mac) == ["a", "b", "c"])
        #expect(outcome.trace.events.contains { $0.stage == .userPause })
        #expect(outcome.trace.events.contains { $0.stage == .userResume })
        #expect(mac.tape.endsReady)
    }
}

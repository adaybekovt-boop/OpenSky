import Foundation
import Testing
@testable import SkyDriveCore

@Suite("AppleScript in its own process")
struct IsolatedScriptTests {
    @Test("osascript errors keep their numbers: no permission, no answer, anything else")
    func errorsKeepTheirNumbers() {
        #expect(ScriptHand.failure("0:30: execution error: Not authorized to send Apple events to Finder. (-1743)", status: 1)
            == .permissionRequired("Автоматизация: macOS не разрешила управлять приложением (Not authorized to send Apple events to Finder.)"))
        if case .actionFailed(let message) = ScriptHand.failure("1:2: execution error: AppleEvent timed out. (-1712)", status: 1) {
            #expect(message.contains("Результат неизвестен"))
        } else {
            Issue.record("A timed-out write may already have happened. Never send it down the permission fallback.")
        }
        #expect(ScriptHand.failure("1:2: execution error: boom", status: 1) == .scriptFailed("boom"))
        #expect(ScriptHand.failure("", status: 3) == .scriptFailed("osascript: код 3"))
    }

    @Test("only scripts that name another app are isolated, and only when the app turns it on")
    func whichScripts() {
        #expect(ScriptHand.talksToApps(#"tell application "Finder" to activate"#))
        #expect(ScriptHand.talksToApps(#"tell application id "com.apple.Safari" to return URL of front document"#))
        #expect(!ScriptHand.talksToApps("set volume output volume 30"))
        #expect(!ScriptHand.talksToApps("output volume of (get volume settings)"))
        #expect(!ScriptHand.isolatesAppScripts)          // off in tests and tools: they have no real apps
    }

    @Test("No replay for unknown scripts or writes. Stop suppresses even a late answer from the OS.")
    func noReplay() async {
        #expect(!ScriptTemplate.finderNewWindow.isReadOnly)
        #expect(!ScriptTemplate.custom(source: "return 1", description: "").isReadOnly)
        #expect(ScriptTemplate.finderFrontFolderPath.isReadOnly)
        let hand = ScriptHand()
        let calls = Guarded(0)
        hand.interceptor = { _ in
            calls.withLock { $0 += 1 }
            withUnsafeCurrentTask { $0?.cancel() }
            return "late"
        }
        let running = Task { try await hand.runSource("write") }
        if case .failure(let error) = await running.result { #expect(error is CancellationError) }
        else { Issue.record("A late reply was reported as success") }
        let stopped = Task {
            try await hand.runSource("write", onFirstAction: { withUnsafeCurrentTask { $0?.cancel() } })
        }
        if case .failure(let error) = await stopped.result { #expect(error is CancellationError) }
        else { Issue.record("A cancelled write started") }
        #expect(calls.withLock { $0 } == 1)
    }

    @Test("a script that answers returns its text without the closing line break")
    func answers() async throws {
        let text = try await ScriptHand.runIsolated("return \"привет, мир\"", probe: { nil })
        #expect(text == "привет, мир")
    }

    @Test("a script error comes back as an error with its message")
    func scriptError() async {
        do {
            _ = try await ScriptHand.runIsolated("error \"нет доступа\" number -1743", probe: { nil })
            Issue.record("the script must fail")
        } catch let error as HandError {
            if case .permissionRequired = error {} else { Issue.record("wrong error: \(error)") }
        } catch {
            Issue.record("wrong error type: \(error)")
        }
    }

    @Test("an app that stops answering ends the script after the grace time, and the person is told which app")
    func hungAppEndsTheScript() async {
        let began = ContinuousClock.now
        do {
            _ = try await ScriptHand.runIsolated("delay 30", hungFor: 0.3, probeEvery: 0.1, probe: { "Safari" })
            Issue.record("the script must be stopped")
        } catch {
            #expect(error as? HandError == .actionFailed("«Safari» сейчас не отвечает. Попробуйте чуть позже"))
        }
        #expect(began.duration(to: .now) < .seconds(10))
    }

    @Test("an answering app does not stop a script that takes a moment; a script past the hard limit is stopped")
    func hardLimit() async throws {
        let ok = try await ScriptHand.runIsolated("delay 0.5\nreturn \"готово\"", hungFor: 0.3, probeEvery: 0.1, probe: { nil })
        #expect(ok == "готово")
        do {
            _ = try await ScriptHand.runIsolated("delay 30", hardLimit: 0.6, probe: { nil })
            Issue.record("the script must be stopped")
        } catch {
            #expect((error as? HandError).map { "\($0)" }?.contains("не завершился") == true)
        }
    }

    @Test("cancelling the task ends the script at once")
    func cancelStops() async {
        let began = ContinuousClock.now
        let task = Task { try await ScriptHand.runIsolated("delay 30", probe: { nil }) }
        try? await Task.sleep(for: .milliseconds(300))
        task.cancel()
        let result = await task.result
        #expect({ if case .failure = result { return true } else { return false } }())
        #expect(began.duration(to: .now) < .seconds(10))
    }
}

import Foundation
import Testing
@testable import SkyDriveCore

private struct UndoneHandler: OperationHandler {
    let ops = ["keys.press", "vol.change"]
    func tier(of op: OpCall) -> HandTier { .keyEvents }
    func perform(_ op: OpCall, context: ExecContext) async throws -> HandActionResult {
        context.markFirst()
        return HandActionResult(tier: .keyEvents, summary: "Успех", visibleConfirmed: false, reply: "Готово")
    }
}

@Suite struct AstraEvidenceTests {
    @Test func interceptedActivationMustActuallyReachTheRequestedApp() async {
        for changed in [false, true] {
            let w = AstraWindow()
            w.state.withLock { $0.bundle = "com.apple.finder"; $0.app = "Finder" }
            let stub = StubProvider(turns: [])
            let rt = await astraRuntime(w, stub)
            let hand = await rt.engine.urlHand
            let calls = Guarded<[String]>([])
            hand.interceptor = { cmd in
                if case .openApp(let app) = cmd {
                    calls.withLock { $0.append(app.bundleID) }
                    if changed { w.state.withLock { $0.bundle = app.bundleID; $0.app = app.displayName } }
                }
                return true
            }
            let out = await rt.run(command: "Открой Brave")
            #expect(out.trace.status == (changed ? .succeeded : .failed))
            #expect((out.trace.offsetMs(for: .visibleResult) != nil) == changed)
            #expect(calls.withLock { $0 } == ["com.brave.Browser"])
            #expect(stub.requests.isEmpty && w.state.withLock { $0.reads == 0 })
        }
    }

    @Test func foregroundBrowserIsNotURLProof() async throws {
        let requested = "https://example.org/path?q=a"
        let url = try #require(URL(string: requested))
        let brave = try #require(astraApps().app(bundleID: "com.brave.Browser"))
        for observed in ["https://example.org/path?q=b", "https://example.org.evil.test/path?q=a", "", requested] {
            let w = AstraWindow()
            let e = await w.engine()
            let hand = await e.urlHand
            let calls = Guarded(0)
            hand.interceptor = { _ in
                calls.withLock { $0 += 1 }
                w.state.withLock { $0.page = BrowserObservation(document: observed) }
                return true
            }
            let plan = ExecutionPlan(inputText: "открой сайт", routeName: "web", confidence: 1, steps: [
                PlanStep(id: "url", action: .openURL(url, inApp: brave), description: "Сайт")])
            let out = await e.execute(plan: plan)
            #expect(out.trace.status == (observed == requested ? .succeeded : .failed), "\(observed)")
            #expect((out.trace.offsetMs(for: .visibleResult) != nil) == (observed == requested))
            #expect(calls.withLock { $0 } == 1)
        }
    }

    @Test func handlerFailureIsNotAnAnswer() async {
        let w = AstraWindow()
        let events = AstraEvents()
        let rt = await astraRuntime(w, StubProvider(turns: []), events: events, registry: OpRegistry(handlers: [UndoneHandler()]))
        let out = await rt.run(command: "Сделай потише")
        #expect(out.trace.status == .failed && out.reply == nil)
        #expect(!(out.trace.outputSummary ?? "").contains("Успех") && !events.texts.contains("Готово"))
        #expect(out.trace.offsetMs(for: .visibleResult) == nil)
    }

    @Test func otherScreenChangeCannotProveANavigationOrClick() async throws {
        for web in [false, true] {
            let w = AstraWindow()
            w.state.withLock { s in
                s.onClick = { state, _ in state.rows.append(astraElement(35, "AXHeading", "Новое уведомление")) }
            }
            _ = try w.captureActiveWindow(maxElements: 80)
            let call = web ? astraTool("web", "open_url", #"{"url":"https://example.org/desired"}"#)
                           : astraTool("click", "click", #"{"ref":"34"}"#)
            let stub = StubProvider(turns: [.init(events: [call, astraTool("r", "reply", #"{"text":"Готово"}"#), astraDone])])
            let rt = await astraRuntime(w, stub)
            let hand = await rt.engine.urlHand
            hand.interceptor = { _ in
                w.state.withLock { s in
                    s.title = "Другая страница"
                    s.page = BrowserObservation(document: "https://example.org/wrong")
                }
                return true
            }
            let agent = try #require(rt.modelAgent)
            let out = await agent.run(text: "Перейди дальше", snapshot: w.latestSnapshot()?.formattedText)
            #expect(out.trace.status == .failed && out.reply == nil, "\(web)")
            #expect(stub.requests.count == 1)
        }
    }
}

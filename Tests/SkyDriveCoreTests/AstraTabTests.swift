import Foundation
import Testing
@testable import SkyDriveCore

/// One fixture window. A backend returning normally is deliberately independent of what it shows.
actor AstraTabs: ChromiumBackend {
    let name = "fixture"
    enum Effect { case normal, delayed, extraBlank, unchanged, wrongWindow, wrongQuery, denied }
    let effect: Effect
    private(set) var opens: [(String, String?, String?)] = []
    private(set) var reads = 0
    init(_ effect: Effect = .normal) { self.effect = effect }

    func listTabs(bundleID: String) async throws -> [TabInfo] {
        try Task.checkCancellation()
        reads += 1
        if effect == .denied { throw HandError.actionFailed("Автоматизация запрещена") }
        let shown = !opens.isEmpty && effect != .unchanged && (effect != .delayed || reads >= 3)
        var rows = [TabInfo(windowID: "41", windowIndex: 1, tabID: "16", index: 1,
                            title: "Home", url: "https://example.org/", active: !shown)]
        if shown, let last = opens.last {
            if effect == .extraBlank {
                rows.append(TabInfo(windowID: "41", windowIndex: 1, tabID: "17", index: 2,
                                    title: "", url: "about:blank", active: false))
            }
            let url = effect == .wrongQuery ? "https://www.youtube.com/results?search_query=other" : last.1 ?? "about:blank"
            rows.append(TabInfo(windowID: effect == .wrongWindow ? "42" : "41", windowIndex: 1, tabID: "18",
                                index: rows.count + 1, title: "New", url: url, active: true))
        }
        return rows
    }
    func openTab(bundleID: String, url: String?, windowID: String?) async throws {
        opens.append((bundleID, url, windowID))
    }
    func closeTabs(bundleID: String, tabs: [TabInfo]) throws { throw HandError.actionFailed("close") }
    func activate(bundleID: String, tab: TabInfo) throws { throw HandError.actionFailed("activate") }
    func newWindow(bundleID: String, url: String?, incognito: Bool) throws { throw HandError.actionFailed("newWindow") }
    func closeWindow(bundleID: String, windowID: String) throws { throw HandError.actionFailed("closeWindow") }
    func navigate(bundleID: String, tab: TabInfo, action: TabNavigation) throws { throw HandError.actionFailed("navigate") }
}

@Suite struct AstraTabTests {
    private func context(_ tabs: AstraTabs, windows: Set<String>? = nil) -> ExecContext {
        var options = RunOptions()
        options.chromiumBackend = tabs
        options.browserScope = BrowserScope(browser: "com.brave.Browser", windowIDs: windows)
        return ExecContext(catalog: astraApps(), hands: HandSet(url: URLWorkspaceHand(), script: ScriptHand(),
            ax: AccessibilityHand(snapshotEngine: MockSnapshotEngine())), options: options)
    }

    @Test func privateDestinationsCannotFallBackToOrdinaryNavigation() async throws {
        let w = AstraWindow()
        let stub = StubProvider(turns: [])
        let rt = await astraRuntime(w, stub)
        let touches = Guarded(0)
        let hand = await rt.engine.urlHand
        hand.interceptor = { _ in touches.withLock { $0 += 1 }; return true }
        let url = try #require(URL(string: "https://example.org/notes"))
        let actions: [StepAction] = [.openURL(url, inApp: nil), .op(OpCall("br.tab.new", ["url": url.absoluteString])),
                                     .op(OpCall("clip.open_url")), .op(OpCall("br.window")),
                                     .op(OpCall("keys.press", ["combo": "cmd+v"]))]
        for raw in ["Перейди на example.org/notes в режиме инкогнито",
                    "Открой скопированный адрес в приватной вкладке",
                    "Please open my notes in a private window"] {
            for action in actions { #expect(RiskTable.requestRefusal(raw, action: action) != nil) }
            let plan = ExecutionPlan(inputText: raw, routeName: "fixture", confidence: 1,
                                     steps: [PlanStep(action: actions[0], description: "Открыть адрес")])
            let out = await rt.engine.execute(plan: plan)
            #expect(out.trace.status == .failed)
            let candidate = SpeculativePlanner.intent(text: raw, plan: plan, router: rt.router, risk: RiskPolicy(), axTrusted: true)
            if case .invalidate = candidate {} else { Issue.record("Не готовить обычное окно заранее") }
            let live = await rt.run(command: raw)
            #expect(live.trace.status != .succeeded)
        }
        #expect(touches.withLock { $0 } == 0)
        #expect(stub.requests.isEmpty)
        let allowed = StepAction.op(OpCall("br.window", ["private": "1"]))
        #expect(RiskTable.requestRefusal("Открой окно инкогнито", action: allowed) == nil)
        for text in ["Напиши Саше про приватное окно", "Что такое режим инкогнито?", "Открой private.example.org"] {
            #expect(RiskTable.requestRefusal(text, action: actions[0]) == nil)
        }
    }

    @Test func localPrivateWindowStillWorksWithoutConsultingAModel() async {
        let stub = StubProvider(turns: [])
        let rt = await astraRuntime(AstraWindow(), stub, registry: OpRegistry(handlers: [ChromiumOps()]))
        let calls = Guarded(0)
        rt.scriptHand.interceptor = { source in
            calls.withLock { $0 += 1 }
            return source.contains("mode of w") ? "incognito\nabout:blank" : ""
        }
        var options = RunOptions()
        options.chromiumBackend = AppleScriptChromiumBackend(script: rt.scriptHand)
        options.browserScope = BrowserScope(browser: "com.brave.Browser", windowIDs: nil)
        await rt.engine.setOptions(options)
        let out = await rt.run(command: "Открой окно инкогнито в Brave")
        #expect(out.trace.status == .succeeded)
        #expect(out.stepResults.first?.visualEvidence == .targetActive)
        #expect(calls.withLock { $0 } == 1)
        #expect(stub.requests.isEmpty)
    }

    @Test func checkPrivateModeBeforeAssigningTheURL() async throws {
        let hand = ScriptHand()
        let source = Guarded<[String]>([])
        let browser = AppleScriptChromiumBackend(script: hand)
        let site = "https://example.org/notes"
        for result in ["", "обычное", "incognito\nhttps://example.org/other", "incognito\n" + site] {
            hand.interceptor = { text in source.withLock { $0.append(text) }; return result }
            let opened: Void? = try? await browser.newWindow(bundleID: "com.brave.Browser", url: site, incognito: true)
            #expect((opened != nil) == (result == "incognito\n" + site))
        }
        let calls = source.withLock { $0 }
        #expect(calls.count == 4)
        for text in calls {
            let check = try #require(text.range(of: "mode of w"))
            let navigation = try #require(text.range(of: "set URL of active tab of w"))
            #expect(check.upperBound < navigation.lowerBound)
            #expect(text.contains("id of front window"))
        }
    }

    @Test func oneNewActiveTab() async throws {
        let tabs = AstraTabs(.delayed)
        let router = CommandRouter(catalog: astraApps(), library: astraLibrary)
        let plan = try #require(router.route("Так, открой новую вкладку YouTube"))
        guard case .op(let call) = plan.steps.first?.action else { Issue.record("нет вкладки"); return }
        let result = try await ChromiumOps().perform(call, context: context(tabs))
        let opens = await tabs.opens
        #expect(opens.count == 1)
        #expect(opens.first?.0 == "com.brave.Browser")
        #expect(opens.first?.1 == "https://www.youtube.com")
        #expect(opens.first?.2 == "41")
        #expect(await tabs.reads == 3)
        #expect(result.visualEvidence == .targetActive)
    }

    @Test func noRetriedOrUnverifiedNavigation() async {
        let call = OpCall("br.tab.new", ["url": "https://www.youtube.com/results?search_query=Mac"])
        for effect in [AstraTabs.Effect.extraBlank, .unchanged, .wrongWindow, .wrongQuery, .denied] {
            let tabs = AstraTabs(effect)
            let result = try? await ChromiumOps().perform(call, context: context(tabs))
            #expect(result == nil, "\(effect)")
            #expect(await tabs.opens.count == (effect == .denied ? 0 : 1))
            #expect(await tabs.reads <= 6)
        }
        for bad in [call, OpCall("br.tab.new", ["browser": "unknown"]), OpCall("br.tab.new", ["url": "javascript:alert(1)"])] {
            let tabs = AstraTabs()
            let result = try? await ChromiumOps().perform(bad, context: context(tabs, windows: bad == call ? ["absent"] : nil))
            #expect(result == nil)
            #expect(await tabs.opens.isEmpty)
        }
    }
}

extension AstraTabTests {
    @Test func closedTabsNeverRestoreIntoAnotherBrowserOrRestrictedWindow() async throws {
        let stack = ClosedTabStack()
        let ops = ChromiumOps(closedTabs: stack)
        let tab = TabInfo(windowID: "41", windowIndex: 1, tabID: "3", index: 3,
                          title: "Archive", url: "https://example.org/archive", active: true)
        stack.push([tab], browser: "com.brave.Browser")
        let tabs = AstraTabs()
        let restore = OpCall("br.tab.restore", ["browser": "com.apple.Safari"])
        let wrongBrowser = try? await ops.perform(restore, context: context(tabs))
        let wrongWindow = try? await ops.perform(OpCall("br.tab.restore"), context: context(tabs, windows: ["42"]))
        #expect(wrongBrowser == nil && wrongWindow == nil)
        #expect(await tabs.opens.isEmpty)
        #expect(stack.pop()?.url == tab.url)
    }
}

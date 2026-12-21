import Foundation
import Testing
@testable import SkyDriveCore

/// Isolated fixtures: no real windows, keys, screenshots, model provider or mouse events.
@Suite("Independent pointer and exact target review")
struct IndependentPointerTests {
    private let bundle = "example.browser"
    private func context(_ backend: (any ChromiumBackend)? = nil) -> ExecContext {
        var opts = RunOptions()
        opts.chromiumBackend = backend
        let app = AppEntry(bundleID: bundle, englishName: "Example", localizedName: "Example",
                           aliases: [], appURL: URL(fileURLWithPath: "/fixture.app"), urlSchemes: [], hasScriptingDictionary: false)
        return ExecContext(catalog: AppCatalog(entries: [app]),
                           hands: HandSet(url: URLWorkspaceHand(), script: ScriptHand(), ax: AccessibilityHand()), options: opts)
    }

    @Test("A point is clicked only in a fresh screenshot; the old point op stays refused")
    func noPointTool() async throws {
        #expect(ModelTools.all.contains { $0.name == "click_at" })
        LastShot.forget()
        let fresh = OpCall("mouse.click", ["x": "7", "y": "1"])
        #expect(try await PointerOps().preflight(fresh, context: context()) == .refuse(PointerOps.noShot))
        let op = OpCall("keys.click_at", ["x":"7", "y":"1", "app":bundle])
        let ctx = context()
        let pre = try await KeyOps().preflight(op, context: ctx)
        #expect(pre == .refuse(KeyOps.manualClick))
        do {
            _ = try await KeyOps().perform(op, context: ctx)
            Issue.record("Legacy coordinate tool executed")
        } catch let error as HandError {
            #expect(error == .actionFailed(KeyOps.manualClick))
        }
    }

    @Test("Exact wheel units never silently become page scrolls")
    func preciseWheel() async throws {
        let pre = try await KeyOps().preflight(OpCall("keys.scroll", ["dir":"down","amount":"3"]), context: context())
        #expect(pre == .refuse(KeyOps.manualScroll))
        #expect(KeyOps().tier(of: OpCall("keys.scroll")) == .accessibility)
    }

    @Test("All 19 titles survive full review; replacing one tab cancels; unchanged batch closes exactly those IDs")
    func tabReview() async throws {
        let all = (1...19).map { i in TabInfo(windowID: "w", windowIndex: 1, tabID: "t\(i)", index: i, title: "Вкладка \(i)", url: "https://example.invalid/\(i)", active: i == 1) }
        let backend = ReviewBrowser(tabs: all)
        var ctx = context(backend)
        let op = OpCall("br.tabs.close", ["scope":"all", "browser":bundle])
        let handler = ChromiumOps()
        let pre = try await handler.preflight(op, context: ctx)
        guard case .confirm(let review) = pre else { Issue.record("Missing review"); return }
        #expect(review.items == all.map(\.title))
        ctx.confirmed = true; ctx.reviewedTargets = review.reviewedTargets
        var changed = all
        changed[18] = TabInfo(windowID: "w", windowIndex: 1, tabID: "new", index: 19,
                              title: all[18].title, url: all[18].url, active: false)
        await backend.replace(changed)
        do {
            _ = try await handler.perform(op, context: ctx)
            Issue.record("Substitution must require new review")
        } catch let error as HandError {
            if case .actionFailed = error {} else { Issue.record("Unexpected error \(error)") }
        }
        let afterChange = await backend.closed
        #expect(afterChange.isEmpty)
        await backend.replace(all)
        _ = try await handler.perform(op, context: ctx)
        let final = await backend.closed
        #expect(final == all.map(\.tabID))
    }

    @Test("Double Escape stop interval is 650ms")
    func doubleEscape() {
        var detector = DoubleTapDetector()
        let presses = [1, 1.64, 2, 2.66].map { detector.press(at: $0) }
        #expect(presses == [false, true, false, false])
    }
}

private actor ReviewBrowser: ChromiumBackend {
    nonisolated let name = "fixture"
    private var tabs: [TabInfo]
    var closed: [String] = []
    init(tabs: [TabInfo]) { self.tabs = tabs }
    func replace(_ next: [TabInfo]) { tabs = next }
    func listTabs(bundleID: String) async throws -> [TabInfo] { tabs }
    func closeTabs(bundleID: String, tabs: [TabInfo]) async throws { closed += tabs.map(\.tabID) }
    func openTab(bundleID: String, url: String?, windowID: String?) async throws { throw HandError.unsupported("fixture") }
    func activate(bundleID: String, tab: TabInfo) async throws { throw HandError.unsupported("fixture") }
    func newWindow(bundleID: String, url: String?, incognito: Bool) async throws { throw HandError.unsupported("fixture") }
    func closeWindow(bundleID: String, windowID: String) async throws { throw HandError.unsupported("fixture") }
    func navigate(bundleID: String, tab: TabInfo, action: TabNavigation) async throws { throw HandError.unsupported("fixture") }
}

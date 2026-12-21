import Foundation
import Testing
@testable import SkyDriveCore

/// «закрой все дубликаты вкладок» and «сохрани все ссылки из этого окна в Заметки» on a fixture browser:
/// no real windows, no Notes, no script.
@Suite("Browser tidy-up: duplicate tabs and links of a window")
struct BrowserTidyOpsTests {
    private let bundle = "example.browser"

    private func context(_ backend: any ChromiumBackend) -> ExecContext {
        var opts = RunOptions()
        opts.chromiumBackend = backend
        let app = AppEntry(bundleID: bundle, englishName: "Example", localizedName: "Example",
                           aliases: [], appURL: URL(fileURLWithPath: "/fixture.app"), urlSchemes: [], hasScriptingDictionary: false)
        return ExecContext(catalog: AppCatalog(entries: [app]),
                           hands: HandSet(url: URLWorkspaceHand(), script: ScriptHand(), ax: AccessibilityHand()), options: opts)
    }

    private func tab(_ id: String, window: Int, _ index: Int, _ url: String, active: Bool = false) -> TabInfo {
        TabInfo(windowID: "w\(window)", windowIndex: window, tabID: id, index: index, title: "Страница \(id)", url: url, active: active)
    }

    /// Two windows. Tabs 3, 5 and 6 repeat a page that an earlier tab has.
    private var tabs: [TabInfo] {
        [
            tab("t1", window: 1, 1, "https://a.example/x", active: true),
            tab("t2", window: 1, 2, "https://b.example/"),
            tab("t3", window: 1, 3, "https://a.example/x#comments"),
            tab("t4", window: 1, 4, "about:blank"),
            tab("t5", window: 2, 1, "https://b.example"),
            tab("t6", window: 2, 2, "https://a.example/x?utm_source=tw&utm_medium=social"),
            tab("t7", window: 2, 3, "https://c.example/"),
        ]
    }

    private let op = OpCall("br.tabs.close", ["scope": "duplicates", "browser": "example.browser"])

    @Test("the later copies are listed for confirmation, the first of each page is not, blank tabs are left out")
    func listed() async throws {
        let backend = FixtureBrowser(tabs: tabs)
        let pre = try await ChromiumOps().preflight(op, context: context(backend))
        guard case .confirm(let review) = pre else { Issue.record("no confirmation"); return }
        #expect(review.items == ["Страница t3", "Страница t5", "Страница t6"])
        #expect(review.action.contains("дубликаты"))
        let closed = await backend.closed
        #expect(closed.isEmpty)
    }

    @Test("after «да» exactly those tabs close, and «отмени» can open them again")
    func closedAfterYes() async throws {
        let backend = FixtureBrowser(tabs: tabs)
        var ctx = context(backend)
        guard case .confirm(let review) = try await ChromiumOps().preflight(op, context: ctx) else { Issue.record("no confirmation"); return }
        ctx.confirmed = true
        ctx.reviewedTargets = review.reviewedTargets
        let result = try await ChromiumOps().perform(op, context: ctx)
        let closed = await backend.closed
        #expect(closed == ["t3", "t5", "t6"])
        #expect(result.undo?.inverse.first?.name == "br.tabs.reopen")
        #expect(result.summary == "Закрыто вкладок: 3")
    }

    @Test("a tab unticked on the card stays open")
    func unticked() async throws {
        let backend = FixtureBrowser(tabs: tabs)
        var ctx = context(backend)
        guard case .confirm(let review) = try await ChromiumOps().preflight(op, context: ctx) else { Issue.record("no confirmation"); return }
        guard let left = review.removing([1]) else { Issue.record("nothing left"); return }
        ctx.confirmed = true
        ctx.reviewedTargets = left.reviewedTargets
        _ = try await ChromiumOps().perform(op, context: ctx)
        let closed = await backend.closed
        #expect(closed == ["t3", "t6"])
    }

    @Test("if the tabs changed after the question, nothing is closed")
    func changed() async throws {
        let backend = FixtureBrowser(tabs: tabs)
        var ctx = context(backend)
        guard case .confirm(let review) = try await ChromiumOps().preflight(op, context: ctx) else { Issue.record("no confirmation"); return }
        ctx.confirmed = true
        ctx.reviewedTargets = review.reviewedTargets
        var other = tabs
        other[2] = tab("t3x", window: 1, 3, "https://a.example/x#comments")      // a different tab took the place
        await backend.replace(other)
        do {
            _ = try await ChromiumOps().perform(op, context: ctx)
            Issue.record("closed tabs that were not shown")
        } catch let error as HandError {
            if case .actionFailed = error {} else { Issue.record("unexpected \(error)") }
        }
        let closed = await backend.closed
        #expect(closed.isEmpty)
    }

    @Test("one duplicate needs no card; none at all is a plain answer")
    func fewAndNone() async throws {
        let one = FixtureBrowser(tabs: [tab("a", window: 1, 1, "https://x.example/p", active: true), tab("b", window: 1, 2, "https://x.example/p#top")])
        let pre = try await ChromiumOps().preflight(op, context: context(one))
        #expect(pre == .proceed)
        _ = try await ChromiumOps().perform(op, context: context(one))
        let closed = await one.closed
        #expect(closed == ["b"])

        let none = FixtureBrowser(tabs: [tab("a", window: 1, 1, "https://x.example/p"), tab("b", window: 1, 2, "https://x.example/q"), tab("c", window: 1, 3, "about:blank"), tab("d", window: 1, 4, "about:blank")])
        let nothing = try await ChromiumOps().preflight(op, context: context(none))
        #expect(nothing == .refuse("Нет подходящих вкладок"))
    }

    @Test("links: no web page in the window is a plain answer and nothing is written")
    func noPages() async throws {
        let backend = FixtureBrowser(tabs: [tab("a", window: 1, 1, "about:blank", active: true), tab("b", window: 1, 2, "chrome://settings")])
        do {
            _ = try await ChromiumOps().perform(OpCall("br.tabs.save_links", ["browser": bundle]), context: context(backend))
            Issue.record("a note was made of nothing")
        } catch let error as HandError {
            #expect(error == .actionFailed("В этом окне нет страниц, ссылки которых можно сохранить"))
        }
    }

    @Test("the new scope and op are known to the library and the registry")
    func registered() {
        #expect(ChromiumOps().ops.contains("br.tabs.save_links"))
        #expect(OpRegistry.allKnownOps.contains("br.tabs.save_links"))
        #expect(ChromiumOps().tier(of: OpCall("br.tabs.save_links")) == .appScript)
    }
}

private actor FixtureBrowser: ChromiumBackend {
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

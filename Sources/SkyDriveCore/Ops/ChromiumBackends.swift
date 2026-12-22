import AppKit
import Foundation

public struct BrowserScope: Sendable, Equatable {
    /// Preferred browser bundle id (nil ⇒ auto).
    public var browser: String?
    /// When set, every operation is confined to these windows (tests run in their own window).
    public var windowIDs: Set<String>?
    public init(browser: String? = nil, windowIDs: Set<String>? = nil) {
        self.browser = browser
        self.windowIDs = windowIDs
    }
}

public struct TabInfo: Sendable, Equatable {
    public let windowID: String
    public let windowIndex: Int
    public let tabID: String
    public let index: Int
    public let title: String
    public let url: String
    public let active: Bool
    public init(windowID: String, windowIndex: Int, tabID: String, index: Int, title: String, url: String, active: Bool) {
        self.windowID = windowID
        self.windowIndex = windowIndex
        self.tabID = tabID
        self.index = index
        self.title = title
        self.url = url
        self.active = active
    }
    public var host: String { URL(string: url)?.host?.lowercased() ?? "" }
}

public enum TabNavigation: String, Sendable { case reload, back, forward }

public protocol ChromiumBackend: Sendable {
    var name: String { get }
    func listTabs(bundleID: String) async throws -> [TabInfo]
    func openTab(bundleID: String, url: String?, windowID: String?) async throws
    func closeTabs(bundleID: String, tabs: [TabInfo]) async throws
    func activate(bundleID: String, tab: TabInfo) async throws
    func newWindow(bundleID: String, url: String?, incognito: Bool) async throws
    func closeWindow(bundleID: String, windowID: String) async throws
    func navigate(bundleID: String, tab: TabInfo, action: TabNavigation) async throws
    /// The visible text of a tab (for «прочитай страницу»). Backends that cannot read pages throw.
    func pageText(bundleID: String, tab: TabInfo) async throws -> String
}

public extension ChromiumBackend {
    func pageText(bundleID: String, tab: TabInfo) async throws -> String {
        throw HandError.unsupported("Этот браузер не даёт прочитать текст страницы")
    }
}

// MARK: - AppleScript backend (the product path: talks to the user's running Chromium browser)

public struct AppleScriptChromiumBackend: ChromiumBackend {
    public let name = "applescript"
    private let script: ScriptHand
    public init(script: ScriptHand) { self.script = script }

    private static let us = Character(UnicodeScalar(31))
    private static let rs = Character(UnicodeScalar(30))

    public func listTabs(bundleID: String) async throws -> [TabInfo] {
        let src = """
        set us to (ASCII character 31)
        set rs to (ASCII character 30)
        tell application id "\(bundleID)"
          set out to ""
          set wi to 0
          repeat with w in windows
            set wi to wi + 1
            set wid to (id of w) as text
            set ai to active tab index of w
            set i to 0
            repeat with t in tabs of w
              set i to i + 1
              set isActive to "0"
              if i = ai then set isActive to "1"
              set out to out & wi & us & wid & us & i & us & ((id of t) as text) & us & isActive & us & (title of t) & us & (URL of t) & rs
            end repeat
          end repeat
          return out
        end tell
        """
        let raw = try await script.readSource(src)
        var tabs: [TabInfo] = []
        for rec in raw.split(separator: Self.rs) {
            let f = rec.split(separator: Self.us, omittingEmptySubsequences: false).map(String.init)
            guard f.count >= 7, let wi = Int(f[0]), let idx = Int(f[2]) else { continue }
            tabs.append(TabInfo(windowID: f[1], windowIndex: wi, tabID: f[3], index: idx, title: f[5], url: f[6], active: f[4] == "1"))
        }
        return tabs
    }

    public func openTab(bundleID: String, url: String?, windowID: String?) async throws {
        guard windowID == nil || windowID.flatMap(Int.init) != nil else { throw HandError.actionFailed("Окно не найдено") }
        let props = url.map { " with properties {URL:\(quoteAS($0))}" } ?? ""
        let target = windowID.map { "window id \($0)" } ?? "front window"
        let src = """
        tell application id "\(bundleID)"
          if (count of windows) = 0 then
            \(windowID == nil ? "" : "error number -1728")
            make new window
            \(url.map { "set URL of active tab of front window to \(quoteAS($0))" } ?? "")
          else
            set w to \(target)
            tell w
              set t to make new tab at end of tabs\(props)
              set active tab index to (count of tabs)
            end tell
            set index of w to 1
          end if
          activate
        end tell
        """
        _ = try await script.runSource(src)
    }

    public func closeTabs(bundleID: String, tabs: [TabInfo]) async throws {
        var lines: [String] = []
        for t in tabs.sorted(by: { ($0.windowID, $0.index) > ($1.windowID, $1.index) }) {
            lines.append("try\nclose (first tab of window id \(t.windowID) whose id is \(t.tabID))\nend try")
        }
        _ = try await script.runSource("tell application id \"\(bundleID)\"\n\(lines.joined(separator: "\n"))\nend tell")
    }

    public func activate(bundleID: String, tab: TabInfo) async throws {
        _ = try await script.runSource("""
        tell application id "\(bundleID)"
          set w to window id \(tab.windowID)
          set active tab index of w to \(tab.index)
          set index of w to 1
          activate
        end tell
        """)
    }

    public func newWindow(bundleID: String, url: String?, incognito: Bool) async throws {
        if let url, !TabDestination.allowed(url) { throw HandError.invalidURL("Нужен обычный адрес сайта.") }
        if incognito {
            // Read the mode of this very window before asking it to navigate.
            // The script returns only the mode and the selected URL, not page text.
            let observed = try await script.runSource("""
            tell application id "\(bundleID)"
              set w to make new window with properties {mode:"incognito"}
              if ((mode of w) as text) is not "incognito" then return ""
              \(url.map { "set URL of active tab of w to \(quoteAS($0))" } ?? "")
              activate
              if (id of front window) is not (id of w) then return ""
              return ((mode of w) as text) & linefeed & (URL of active tab of w)
            end tell
            """)
            try Task.checkCancellation()
            let parts = observed.split(separator: "\n", maxSplits: 1, omittingEmptySubsequences: false)
            guard parts.count == 2, parts[0] == "incognito",
                  url == nil || TabDestination.matches(String(parts[1]), requested: url) else {
                throw HandError.actionFailed(RiskTable.privateWindowRequired)
            }
            return
        }
        _ = try await script.runSource("""
        tell application id "\(bundleID)"
          set w to make new window
          \(url.map { "set URL of active tab of w to \(quoteAS($0))" } ?? "")
          activate
        end tell
        """)
    }

    public func closeWindow(bundleID: String, windowID: String) async throws {
        _ = try await script.runSource("tell application id \"\(bundleID)\" to close window id \(windowID)")
    }

    public func navigate(bundleID: String, tab: TabInfo, action: TabNavigation) async throws {
        let verb = ["reload": "reload", "back": "go back", "forward": "go forward"][action.rawValue] ?? "reload"
        _ = try await script.runSource("tell application id \"\(bundleID)\" to \(verb) (first tab of window id \(tab.windowID) whose id is \(tab.tabID))")
    }

    public func pageText(bundleID: String, tab: TabInfo) async throws -> String {
        do {
            return try await script.runSource("""
            tell application id "\(bundleID)"
              execute (first tab of window id \(tab.windowID) whose id is \(tab.tabID)) javascript "document.body ? document.body.innerText : ''"
            end tell
            """)
        } catch {
            let text = (error as? LocalizedError)?.errorDescription ?? "\(error)"
            if text.lowercased().contains("javascript") {
                throw HandError.permissionRequired("браузер: включите «Вид → Разработчикам → Разрешить JavaScript из Apple Events»")
            }
            throw error
        }
    }
}

// MARK: - CDP backend (talks to a Chromium started with --remote-debugging-port; used by the test harness)

public struct CDPChromiumBackend: ChromiumBackend {
    public let name = "cdp"
    public let port: Int
    public init(port: Int) { self.port = port }

    private struct Target: Decodable { let id: String; let title: String; let url: String; let type: String; let webSocketDebuggerUrl: String? }

    private func get(_ path: String, method: String = "GET") async throws -> Data {
        guard let url = URL(string: "http://127.0.0.1:\(port)\(path)") else { throw HandError.invalidURL(path) }
        var req = URLRequest(url: url, timeoutInterval: 5)
        req.httpMethod = method
        let (data, _) = try await URLSession.shared.data(for: req)
        return data
    }

    public func listTabs(bundleID: String) async throws -> [TabInfo] {
        let data = try await get("/json/list")
        let targets = try JSONDecoder().decode([Target].self, from: data).filter { $0.type == "page" }
        // /json/list is ordered most-recently-active first.
        return targets.enumerated().map { i, t in
            TabInfo(windowID: "cdp", windowIndex: 1, tabID: t.id, index: targets.count - i, title: t.title, url: t.url, active: i == 0)
        }.sorted { $0.index < $1.index }
    }

    public func openTab(bundleID: String, url: String?, windowID: String?) async throws {
        let target = url.map { "?" + ($0.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? "") } ?? "?about:blank"
        _ = try await get("/json/new\(target)", method: "PUT")
    }

    public func closeTabs(bundleID: String, tabs: [TabInfo]) async throws {
        for t in tabs { _ = try await get("/json/close/\(t.tabID)") }
    }

    public func activate(bundleID: String, tab: TabInfo) async throws {
        _ = try await get("/json/activate/\(tab.tabID)")
    }

    public func newWindow(bundleID: String, url: String?, incognito: Bool) async throws {
        guard !incognito else { throw HandError.unsupported(RiskTable.privateWindowRequired) }
        _ = try await browserCall("Target.createTarget", ["url": url ?? "about:blank", "newWindow": true])
    }

    public func closeWindow(bundleID: String, windowID: String) async throws {
        throw HandError.unsupported("CDP: закрытие окна не поддерживается")
    }

    public func navigate(bundleID: String, tab: TabInfo, action: TabNavigation) async throws {
        let wsURL = "ws://127.0.0.1:\(port)/devtools/page/\(tab.tabID)"
        switch action {
        case .reload: _ = try await call(wsURL, "Page.reload", [:])
        case .back, .forward:
            let hist = try await call(wsURL, "Page.getNavigationHistory", [:])
            guard let result = hist["result"] as? [String: Any], let idx = result["currentIndex"] as? Int,
                  let entries = result["entries"] as? [[String: Any]] else { return }
            let target = action == .back ? idx - 1 : idx + 1
            guard entries.indices.contains(target), let id = entries[target]["id"] as? Int else { return }
            _ = try await call(wsURL, "Page.navigateToHistoryEntry", ["entryId": id])
        }
    }

    /// Gracefully closes the whole browser instance (used by the test harness for its own sandbox browser only).
    public func closeBrowser() async {
        _ = try? await browserCall("Browser.close", [:])
    }

    public func isReachable() async -> Bool {
        (try? await get("/json/version")) != nil
    }

    private func browserCall(_ method: String, _ params: [String: Any]) async throws -> [String: Any] {
        let v = try await get("/json/version")
        guard let obj = try JSONSerialization.jsonObject(with: v) as? [String: Any], let ws = obj["webSocketDebuggerUrl"] as? String else {
            throw HandError.actionFailed("CDP: нет browser endpoint")
        }
        return try await call(ws, method, params)
    }

    private func call(_ wsURL: String, _ method: String, _ params: [String: Any]) async throws -> [String: Any] {
        guard let url = URL(string: wsURL) else { throw HandError.invalidURL(wsURL) }
        let task = URLSession.shared.webSocketTask(with: url)
        task.resume()
        defer { task.cancel(with: .goingAway, reason: nil) }
        let payload = try JSONSerialization.data(withJSONObject: ["id": 1, "method": method, "params": params])
        try await task.send(.string(String(decoding: payload, as: UTF8.self)))
        while true {
            let msg = try await task.receive()
            let data: Data
            switch msg {
            case .string(let s): data = Data(s.utf8)
            case .data(let d): data = d
            @unknown default: continue
            }
            if let obj = try JSONSerialization.jsonObject(with: data) as? [String: Any], (obj["id"] as? Int) == 1 { return obj }
        }
    }
}

/// Tabs closed by the agent, newest last, so «верни закрытую вкладку» works without any permission.
public final class ClosedTabStack: Sendable {
    public static let shared = ClosedTabStack()
    private struct Entry {
        let url: String
        let title: String
        let browser: String?
        let window: String
    }
    private let stack = Guarded<[Entry]>([])
    public func push(_ tabs: [TabInfo]) { push(tabs, browser: nil) }
    func push(_ tabs: [TabInfo], browser: String?) {
        stack.withLock { s in
            for t in tabs where !t.url.isEmpty && t.url != "about:blank" {
                s.append(Entry(url: t.url, title: t.title, browser: browser, window: t.windowID))
            }
            if s.count > 50 { s.removeFirst(s.count - 50) }
        }
    }
    func pop() -> (url: String, title: String)? { pop(browser: nil, windows: nil) }
    func pop(browser: String?, windows: Set<String>?) -> (url: String, title: String)? {
        stack.withLock { s in
            guard let i = s.lastIndex(where: {
                (browser == nil || $0.browser == nil || $0.browser == browser) && windows?.contains($0.window) != false
            }) else { return nil }
            let entry = s.remove(at: i)
            return (entry.url, entry.title)
        }
    }
    public func clear() { stack.withLock { $0.removeAll() } }
    /// Tabs that came back another way (undo): «верни закрытую вкладку» must not open them a second time.
    func discard(urls: [String], browser: String? = nil) {
        stack.withLock { s in
            for u in urls.reversed() {
                if let i = s.lastIndex(where: { $0.url == u && (browser == nil || $0.browser == browser) }) { s.remove(at: i) }
            }
        }
    }
}

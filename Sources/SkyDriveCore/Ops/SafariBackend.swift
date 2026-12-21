import Foundation

/// Safari tabs through its own AppleScript dictionary. Safari has no tab ids: a tab is addressed by window id and
/// index, and every close checks that the tab at that index is still the same page (URL, or title for a blank tab).
public struct SafariBackend: ChromiumBackend {
    public let name = "safari"
    private let script: ScriptHand
    public init(script: ScriptHand) { self.script = script }

    public static let bundleIDs: Set<String> = ["com.apple.Safari", "com.apple.SafariTechnologyPreview"]
    public static func handles(_ bundleID: String) -> Bool { bundleIDs.contains(bundleID) }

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
            try
              set wid to (id of w) as text
              set ct to index of current tab of w
              set wi to wi + 1
              set i to 0
              repeat with t in tabs of w
                set i to i + 1
                set isActive to "0"
                if i = ct then set isActive to "1"
                set u to ""
                try
                  set u to (URL of t) as text
                end try
                if u is "missing value" then set u to ""
                set n to ""
                try
                  set n to (name of t) as text
                end try
                set out to out & wi & us & wid & us & i & us & i & us & isActive & us & n & us & u & rs
              end repeat
            end try
          end repeat
          return out
        end tell
        """
        return Self.parse(try await script.readSource(src))
    }

    /// Records: window index, window id, tab index, tab id (= index), active, title, URL.
    static func parse(_ raw: String) -> [TabInfo] {
        var tabs: [TabInfo] = []
        for rec in raw.split(separator: rs) {
            let f = rec.split(separator: us, omittingEmptySubsequences: false).map(String.init)
            guard f.count >= 7, let wi = Int(f[0]), let idx = Int(f[2]) else { continue }
            tabs.append(TabInfo(windowID: f[1], windowIndex: wi, tabID: f[3], index: idx, title: f[5], url: f[6], active: f[4] == "1"))
        }
        return tabs
    }

    public func openTab(bundleID: String, url: String?, windowID: String?) async throws {
        guard windowID == nil || windowID.flatMap(Int.init) != nil else { throw HandError.actionFailed("Окно не найдено") }
        let props = url.map { " with properties {URL:\(quoteAS($0))}" } ?? ""
        let target = windowID.flatMap { Int($0) }.map { "window id \($0)" } ?? "front window"
        _ = try await script.runSource("""
        tell application id "\(bundleID)"
          if (count of windows) = 0 then
            \(windowID == nil ? "" : "error number -1728")
            make new document\(props)
          else
            set w to \(target)
            tell w to set current tab to (make new tab at end of tabs\(props))
            set index of w to 1
          end if
          activate
        end tell
        """)
    }

    /// Highest index first in each window, so the indices of the tabs still to close do not shift.
    static func closeSource(bundleID: String, tabs: [TabInfo]) -> String {
        var lines: [String] = []
        for t in tabs.sorted(by: { ($0.windowID, $0.index) > ($1.windowID, $1.index) }) {
            guard let wid = Int(t.windowID) else { continue }
            let check = t.url.isEmpty ? "((name of t) as text) is \(quoteAS(t.title))" : "((URL of t) as text) is \(quoteAS(t.url))"
            lines.append("""
            try
              set t to tab \(t.index) of window id \(wid)
              if \(check) then close t
            end try
            """)
        }
        return "tell application id \"\(bundleID)\"\n\(lines.joined(separator: "\n"))\nend tell"
    }

    public func closeTabs(bundleID: String, tabs: [TabInfo]) async throws {
        _ = try await script.runSource(Self.closeSource(bundleID: bundleID, tabs: tabs))
    }

    public func activate(bundleID: String, tab: TabInfo) async throws {
        guard let wid = Int(tab.windowID) else { throw HandError.actionFailed("Окно Safari не найдено") }
        _ = try await script.runSource("""
        tell application id "\(bundleID)"
          set w to window id \(wid)
          set current tab of w to tab \(tab.index) of w
          set index of w to 1
          activate
        end tell
        """)
    }

    public func newWindow(bundleID: String, url: String?, incognito: Bool) async throws {
        if incognito {
            throw HandError.unsupported("Частное окно Safari скрипт открыть не может: нажмите ⇧⌘N")
        }
        let props = url.map { " with properties {URL:\(quoteAS($0))}" } ?? ""
        _ = try await script.runSource("""
        tell application id "\(bundleID)"
          make new document\(props)
          activate
        end tell
        """)
    }

    public func closeWindow(bundleID: String, windowID: String) async throws {
        guard let wid = Int(windowID) else { throw HandError.actionFailed("Окно Safari не найдено") }
        _ = try await script.runSource("tell application id \"\(bundleID)\" to close window id \(wid)")
    }

    public func navigate(bundleID: String, tab: TabInfo, action: TabNavigation) async throws {
        guard let wid = Int(tab.windowID) else { throw HandError.actionFailed("Окно Safari не найдено") }
        let body: String
        switch action {
        case .reload: body = "set URL of t to ((URL of t) as text)"
        case .back: body = "do JavaScript \"history.back()\" in t"
        case .forward: body = "do JavaScript \"history.forward()\" in t"
        }
        do {
            _ = try await script.runSource("""
            tell application id "\(bundleID)"
              set t to tab \(tab.index) of window id \(wid)
              \(body)
            end tell
            """)
        } catch {
            throw Self.friendly(error)
        }
    }

    public func pageText(bundleID: String, tab: TabInfo) async throws -> String {
        guard let wid = Int(tab.windowID) else { throw HandError.actionFailed("Окно Safari не найдено") }
        do {
            return try await script.runSource("""
            tell application id "\(bundleID)"
              do JavaScript "document.body ? document.body.innerText : ''" in tab \(tab.index) of window id \(wid)
            end tell
            """)
        } catch {
            throw Self.friendly(error)
        }
    }

    /// Safari refuses JavaScript from scripts until the user allows it once.
    static func friendly(_ error: Error) -> Error {
        let text = (error as? LocalizedError)?.errorDescription ?? "\(error)"
        if text.lowercased().contains("javascript") {
            return HandError.permissionRequired("Safari: включите «Разработка → Разрешить JavaScript из Apple Events»")
        }
        return error
    }
}

import AppKit
import ApplicationServices

/// «Показывать действия»: before a step the agent pointer flies to what the step works on and the step
/// goes through the visible macOS surface (a Dock icon, Spotlight, the address bar) when one is safe to use.
/// The user's own mouse never moves: presses go through Accessibility, text through key events.
public enum ShowActions {
    public static let defaultsKey = "skydrive.showActions"
    public static var stored: Bool {
        get { UserDefaults.standard.object(forKey: defaultsKey) as? Bool ?? true }
        set { UserDefaults.standard.set(newValue, forKey: defaultsKey) }
    }
}

/// Flies the agent pointer to a rectangle (global, top-left origin, as Accessibility reports it), plays the click
/// when `click` is true, and returns once it has arrived. Returns at once when the pointer is switched off.
public typealias StepPresenter = @Sendable (_ target: CGRect, _ caption: String, _ click: Bool) async -> Void

enum AXQuick {
    static func attr(_ e: AXUIElement, _ key: String) -> CFTypeRef? {
        var out: CFTypeRef?
        return AXUIElementCopyAttributeValue(e, key as CFString, &out) == .success ? out : nil
    }
    static func element(_ v: CFTypeRef?) -> AXUIElement? {
        guard let v, CFGetTypeID(v) == AXUIElementGetTypeID() else { return nil }
        return unsafeBitCast(v, to: AXUIElement.self)
    }
    static func children(_ e: AXUIElement) -> [AXUIElement] {
        (attr(e, kAXChildrenAttribute as String) as? [AXUIElement]) ?? []
    }
    static func string(_ e: AXUIElement, _ key: String) -> String? { attr(e, key) as? String }
    static func frame(_ e: AXUIElement) -> CGRect? {
        guard let p = attr(e, kAXPositionAttribute as String), let s = attr(e, kAXSizeAttribute as String),
              CFGetTypeID(p) == AXValueGetTypeID(), CFGetTypeID(s) == AXValueGetTypeID() else { return nil }
        var pt = CGPoint.zero, sz = CGSize.zero
        AXValueGetValue(unsafeBitCast(p, to: AXValue.self), .cgPoint, &pt)
        AXValueGetValue(unsafeBitCast(s, to: AXValue.self), .cgSize, &sz)
        guard sz.width > 0, sz.height > 0 else { return nil }
        return CGRect(origin: pt, size: sz)
    }
    /// Screens in Accessibility coordinates (origin at the top-left of the primary display).
    static var screens: [CGRect] {
        guard let primary = NSScreen.screens.first else { return [] }
        return NSScreen.screens.map { CGRect(x: $0.frame.minX, y: primary.frame.height - $0.frame.maxY, width: $0.frame.width, height: $0.frame.height) }
    }
    /// Pulled inside the nearest screen: an auto-hidden Dock reports icons below the bottom edge.
    static func onScreen(_ r: CGRect) -> CGRect {
        guard let s = screens.min(by: { dist($0, r) < dist($1, r) }) else { return r }
        var out = r
        out.origin.x = min(max(out.minX, s.minX), s.maxX - out.width)
        out.origin.y = min(max(out.minY, s.minY), s.maxY - min(out.height, 8))
        return out
    }
    private static func dist(_ a: CGRect, _ b: CGRect) -> CGFloat {
        a.intersects(b) ? 0 : hypot(a.midX - b.midX, a.midY - b.midY)
    }
}

enum SyntheticKeys {
    static func press(_ code: CGKeyCode, flags: CGEventFlags = []) {
        let src = CGEventSource(stateID: .privateState)
        for down in [true, false] {
            guard let e = CGEvent(keyboardEventSource: src, virtualKey: code, keyDown: down) else { continue }
            e.flags = flags
            SyntheticEvent.tag(e)
            e.post(tap: .cghidEventTap)
        }
    }
    static func type(_ text: String) async throws {
        let src = CGEventSource(stateID: .privateState)
        for ch in text {
            try Task.checkCancellation()
            var units = Array(String(ch).utf16)
            for down in [true, false] {
                guard let e = CGEvent(keyboardEventSource: src, virtualKey: 0, keyDown: down) else { continue }
                e.keyboardSetUnicodeString(stringLength: units.count, unicodeString: &units)
                SyntheticEvent.tag(e)
                e.post(tap: .cghidEventTap)
            }
            try await Task.sleep(for: .milliseconds(14))   // visible typing, still fast
        }
    }
}

/// The Dock lists every pinned and every running app; its items accept AXPress.
enum DockItems {
    static func find(_ app: AppEntry) -> (AXUIElement, CGRect)? {
        guard AXIsProcessTrusted(),
              let dock = NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.dock").first else { return nil }
        let root = AXUIElementCreateApplication(dock.processIdentifier)
        let wanted = app.appURL.standardizedFileURL.path
        for list in AXQuick.children(root) where AXQuick.string(list, kAXRoleAttribute as String) == "AXList" {
            for item in AXQuick.children(list) where AXQuick.string(item, kAXSubroleAttribute as String) == "AXApplicationDockItem" {
                var same = false
                if let u = AXQuick.attr(item, kAXURLAttribute as String), CFGetTypeID(u) == CFURLGetTypeID() {
                    same = (u as? URL)?.standardizedFileURL.path == wanted
                }
                if !same, let title = AXQuick.string(item, kAXTitleAttribute as String) {
                    same = title == app.displayName || title == app.localizedName || title == app.englishName
                }
                if same, let f = AXQuick.frame(item) { return (item, f) }
            }
        }
        return nil
    }
}

/// Spotlight, only when its shortcut is surely ⌘Space and nothing else (input source switching) owns it.
enum SpotlightLauncher {
    static let bundleID = "com.apple.Spotlight"

    static var shortcutIsCommandSpace: Bool {
        let hotkeys = UserDefaults(suiteName: "com.apple.symbolichotkeys")?.dictionary(forKey: "AppleSymbolicHotKeys") ?? [:]
        func commandSpace(_ id: String) -> Bool? {
            guard let e = hotkeys[id] as? [String: Any] else { return nil }
            if let on = e["enabled"] as? NSNumber, !on.boolValue { return false }
            guard let v = e["value"] as? [String: Any], let p = v["parameters"] as? [NSNumber], p.count >= 3 else { return nil }
            return p[1].intValue == 49 && p[2].intValue == 1_048_576
        }
        // 60/61: «select previous / next input source». If one of them is ⌘Space, Spotlight is not.
        if commandSpace("60") == true || commandSpace("61") == true { return false }
        return commandSpace("64") ?? true
    }

    static func window() -> AXUIElement? {
        guard let s = NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).first else { return nil }
        let root = AXUIElementCreateApplication(s.processIdentifier)
        return (AXQuick.attr(root, kAXWindowsAttribute as String) as? [AXUIElement])?.first { AXQuick.frame($0) != nil }
    }
}

enum FocusTargets {
    /// What the keyboard is about to act on, sized so the pointer lands on its start, not in the middle of a page.
    static func focused() -> CGRect? {
        guard AXIsProcessTrusted() else { return nil }
        let sys = AXUIElementCreateSystemWide()
        guard let el = AXQuick.element(AXQuick.attr(sys, kAXFocusedUIElementAttribute as String)),
              let f = AXQuick.frame(el) else { return nil }
        if f.width <= 640 && f.height <= 160 { return f }
        return CGRect(x: f.minX + 12, y: f.minY + 10, width: 36, height: 24)
    }

    /// The address field near the top of the front window of a browser (Chromium, Safari, Firefox).
    static func addressBar(pid: pid_t) -> CGRect? {
        guard AXIsProcessTrusted() else { return nil }
        let app = AXUIElementCreateApplication(pid)
        guard let win = AXQuick.element(AXQuick.attr(app, kAXFocusedWindowAttribute as String)) ?? AXQuick.element(AXQuick.attr(app, kAXMainWindowAttribute as String)),
              let wf = AXQuick.frame(win) else { return nil }
        var queue: [(AXUIElement, Int)] = [(win, 0)]
        var seen = 0
        while !queue.isEmpty, seen < 500 {
            let (e, depth) = queue.removeFirst()
            seen += 1
            let role = AXQuick.string(e, kAXRoleAttribute as String)
            if role == "AXTextField" || role == "AXComboBox", let f = AXQuick.frame(e), f.minY - wf.minY < 120, f.width > 120 { return f }
            if role == "AXWebArea" { continue }                 // never walk into page content
            if depth < 9 { queue += AXQuick.children(e).map { ($0, depth + 1) } }
        }
        return nil
    }
}

enum VisibleOpener {
    static let browsers: Set<String> = ["com.brave.Browser", "com.google.Chrome", "com.microsoft.edgemac", "company.thebrowser.Browser", "com.apple.Safari", "org.mozilla.firefox", "com.vivaldi.Vivaldi", "com.operasoftware.Opera", "ru.yandex.desktop.yandex-browser"]

    static func isFront(_ bundleID: String) -> Bool { NSWorkspace.shared.frontmostApplication?.bundleIdentifier == bundleID }

    static func waitFront(_ bundleID: String, seconds: Double) async -> Bool {
        let deadline = ContinuousClock.now + .milliseconds(Int(seconds * 1000))
        while ContinuousClock.now < deadline {
            if isFront(bundleID) { return true }
            try? await Task.sleep(for: .milliseconds(40))
        }
        return isFront(bundleID)
    }

    /// Opens an app the way a person would: its Dock icon, else Spotlight. nil ⇒ not possible here, caller launches directly.
    /// Each path checks that the app really came to the front; a path that did not work leaves nothing behind.
    static func openApp(_ app: AppEntry, presenter: StepPresenter, markFirst: @Sendable () -> Void) async throws -> HandActionResult? {
        if isFront(app.bundleID) { return nil }
        if let (item, frame) = DockItems.find(app) {
            await presenter(AXQuick.onScreen(frame), "Открываю \(app.displayName)", true)
            try Task.checkCancellation()
            markFirst()
            if AXUIElementPerformAction(item, kAXPressAction as CFString) == .success, await waitFront(app.bundleID, seconds: 2.5) {
                return HandActionResult(tier: .accessibility, summary: "Открыто через Dock: \(app.displayName)", visibleConfirmed: true, visualEvidence: .targetActive)
            }
            return nil
        }
        guard SpotlightLauncher.shortcutIsCommandSpace, AXIsProcessTrusted(), SpotlightLauncher.window() == nil else { return nil }
        SyntheticKeys.press(49, flags: .maskCommand)
        var field: AXUIElement?
        for _ in 0..<30 {
            try Task.checkCancellation()
            if let w = SpotlightLauncher.window() { field = w; break }
            try await Task.sleep(for: .milliseconds(25))
        }
        // No Spotlight window: nothing is typed anywhere else.
        guard let field, let wf = AXQuick.frame(field) else { return nil }
        await presenter(CGRect(x: wf.minX + 20, y: wf.minY + 8, width: 60, height: max(24, min(wf.height, 48) - 16)), "Ищу \(app.displayName)", true)
        markFirst()
        let name = app.appURL.deletingPathExtension().lastPathComponent
        try await SyntheticKeys.type(name)
        try await Task.sleep(for: .milliseconds(420))
        guard SpotlightLauncher.window() != nil else { return nil }
        SyntheticKeys.press(36)                              // Return
        if await waitFront(app.bundleID, seconds: 3) {
            return HandActionResult(tier: .keyEvents, summary: "Открыто через Spotlight: \(app.displayName)", visibleConfirmed: true, visualEvidence: .targetActive)
        }
        if SpotlightLauncher.window() != nil { SyntheticKeys.press(53) }   // Esc: close what is left open
        return nil
    }

    /// Where the pointer goes before a step, and whether it «clicks» there.
    static func target(for step: PlanStep, axFrame: (Int) -> CGRect?) -> (CGRect, Bool)? {
        if let item = step.playbackTarget { return axFrame(item.ref).map { ($0, true) } }
        switch step.action {
        case .clickElementRef(let ref):
            return axFrame(ref).map { ($0, true) }
        case .openURL(_, let app):
            let front = NSWorkspace.shared.frontmostApplication
            if let front, let id = front.bundleIdentifier, browsers.contains(id), app == nil || app?.bundleID == id,
               let bar = addressBar(front.processIdentifier) { return (bar, true) }
            if let app, let (_, f) = DockItems.find(app) { return (AXQuick.onScreen(f), true) }
            return nil
        case .hideApp(let app):
            return DockItems.find(app).map { (AXQuick.onScreen($0.1), false) }
        case .op(let call) where call.name == "keys.type" || call.name == "keys.press":
            return FocusTargets.focused().map { ($0, false) }
        default:
            return nil
        }
    }
    private static func addressBar(_ pid: pid_t) -> CGRect? { FocusTargets.addressBar(pid: pid) }
}

/// After a page opens and more steps follow, wait until the front tab of a Chromium browser stops loading (≤ 6 s).
enum PageLoad {
    static let chromium: Set<String> = ["com.brave.Browser", "com.google.Chrome", "com.microsoft.edgemac", "com.vivaldi.Vivaldi"]

    static func waitIfBrowser(script: ScriptHand) async {
        guard let front = NSWorkspace.shared.frontmostApplication, let id = front.bundleIdentifier, chromium.contains(id),
              PermissionCenter.shared.status(.automation(id)) == .granted else { return }
        let source = """
        with timeout of 1 second
            tell application id "\(id)"
                if (count of windows) is 0 then return "false"
                return loading of active tab of front window
            end tell
        end timeout
        """
        let deadline = ContinuousClock.now + .seconds(6)
        try? await Task.sleep(for: .milliseconds(150))
        while ContinuousClock.now < deadline, !Task.isCancelled {
            guard let r = try? await script.runSource(source) else { return }
            if r.trimmingCharacters(in: .whitespacesAndNewlines) != "true" { return }
            try? await Task.sleep(for: .milliseconds(150))
        }
    }
}

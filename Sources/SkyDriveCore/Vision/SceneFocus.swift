import AppKit
import ApplicationServices
import Carbon.HIToolbox

/// No Accessibility prompt or remote AX call is needed to track a window. The more
/// expensive hit test is reserved for a direct question about the mouse pointer.
enum SceneFocus: Equatable, Sendable {
    case window(SceneScope)
    case unavailable
    case asleep
    case shielded
    case permission

    static let privateTitles = [
        "приватный просмотр", "приватное окно", "частный доступ", "режим инкогнито", "инкогнито",
        "private browsing", "private window", "incognito", "inprivate", "privates fenster",
        "интернет-банк", "онлайн-банк", "online banking", "личный кабинет банка",
        "пароль apple", "apple id password", "verification code", "код подтверждения"
    ]

    static func allows(front: FrontApp, title: String?, extraBundles: [String], extraTitles: [String]) -> Bool {
        guard front.pid > 0, let bundle = front.bundleID, !bundle.isEmpty else { return false }
        if (title ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            // A hidden title must not silently bypass a title-based exclusion.
            if !extraTitles.isEmpty || ["safari","chrome","brave","firefox","edge","arc","opera","vivaldi"]
                .contains(where: { bundle.lowercased().contains($0) }) { return false }
        }
        if bundle.lowercased() == "com.apple.loginwindow" { return false }
        return SensitiveWindowShield.reason(bundleID: bundle, appName: front.name, windowTitle: title,
                                            extraBundles: extraBundles, extraTitles: extraTitles + privateTitles) == nil
    }

    /// The process may start after a sleep notification was sent. The session
    /// dictionary's optional lock hint is an additional veto only. A missing
    /// session, sleeping display or switched user always disables capture.
    static func sessionAvailable() -> Bool {
        guard CGDisplayIsAsleep(CGMainDisplayID()) == 0,
              let info = CGSessionCopyCurrentDictionary() as? [String: Any] else { return false }
        return allowsSession(onConsole: info[kCGSessionOnConsoleKey] as? Bool,
                             locked: info["CGSSessionScreenIsLocked"] as? Bool)
    }

    static func allowsSession(onConsole: Bool?, locked: Bool?) -> Bool {
        onConsole == true && locked != true
    }

    static func matches(_ geometry: CGRect, _ candidate: CGRect) -> Bool {
        abs(geometry.minX - candidate.minX) <= 2 && abs(geometry.minY - candidate.minY) <= 2 &&
        abs(geometry.maxX - candidate.maxX) <= 2 && abs(geometry.maxY - candidate.maxY) <= 2
    }

    static func current(allowAXLabel: Bool = false) -> SceneFocus {
        guard sessionAvailable() else { return .asleep }
        let recording = CGPreflightScreenCaptureAccess()
        guard recording || (allowAXLabel && AXIsProcessTrusted()) else { return .permission }
        guard !IsSecureEventInputEnabled() else { return .shielded }
        guard let front = SensitiveWindowShield.systemFrontApp(),
              front.pid != ProcessInfo.processInfo.processIdentifier,
              front.bundleID != Bundle.main.bundleIdentifier else { return .unavailable }
        guard let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements],
                                                   kCGNullWindowID) as? [[String: Any]] else { return .unavailable }
        var candidate: [String: Any]?
        for row in list {
            if let owner = row[kCGWindowOwnerName as String] as? String,
               SensitiveWindowShield.systemDialogOwners.contains(owner) { return .shielded }
            guard candidate == nil, (row[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value == front.pid,
                  (row[kCGWindowLayer as String] as? NSNumber)?.intValue == 0,
                  (row[kCGWindowAlpha as String] as? NSNumber)?.doubleValue ?? 1 > 0 else { continue }
            candidate = row
        }
        guard let candidate, let number = candidate[kCGWindowNumber as String] as? NSNumber,
              let dict = candidate[kCGWindowBounds as String] as? [String: Any],
              let frame = CGRect(dictionaryRepresentation: dict as CFDictionary),
              frame.width >= 80, frame.height >= 60 else { return .unavailable }
        var title = candidate[kCGWindowName as String] as? String
        if !recording {
            // macOS withholds other apps' window titles without Screen Recording.
            // AX may still answer a direct label question. Bind its focused window
            // to the visible window before considering any accessibility text.
            guard SensitiveWindowShield.reason(bundleID: front.bundleID, appName: front.name,
                                                extraBundles: SensitiveWindowShield.storedBundles) == nil else { return .shielded }
            let app = AXUIElementCreateApplication(front.pid)
            AXUIElementSetMessagingTimeout(app, 0.08)
            guard let window = AXQuick.element(AXQuick.attr(app, kAXFocusedWindowAttribute as String)) else { return .unavailable }
            AXUIElementSetMessagingTimeout(window, 0.08)
            guard let bounds = AXQuick.frame(window), matches(frame, bounds) else { return .unavailable }
            title = AXQuick.string(window, kAXTitleAttribute as String)
        }
        guard allows(front: front, title: title, extraBundles: SensitiveWindowShield.storedBundles,
                     extraTitles: SensitiveWindowShield.storedTitles) else { return .shielded }
        return .window(SceneScope(pid: front.pid, windowID: number.uint32Value,
                                  titleID: (title ?? "").hashValue, frame: frame))
    }

    /// macOS returns global coordinates with the same top-left origin used by AX and CGWindow.
    static func fullscreen(_ scope: SceneScope) -> Bool {
        var id = CGDirectDisplayID()
        var count: UInt32 = 0
        let mid = CGPoint(x: scope.frame.midX, y: scope.frame.midY)
        guard CGGetDisplaysWithPoint(mid, 1, &id, &count) == .success, count == 1 else { return false }
        return scope.frame.insetBy(dx: -2, dy: -2).contains(CGDisplayBounds(id))
    }
}

enum PointerLabel {
    private static let roles: Set<String> = [
        "AXStaticText", "AXButton", "AXLink", "AXMenuItem", "AXCheckBox",
        "AXRadioButton", "AXPopUpButton", "AXImage", "AXTab"
    ]

    // One IPC per group. Unsupported attributes are AXValue errors and do not
    // cast to a String or AXUIElement. Never request a value until the role is known.
    private static func attributes(_ element: AXUIElement, _ names: [String]) -> [AnyObject]? {
        var result: CFArray?
        guard AXUIElementCopyMultipleAttributeValues(element, names as CFArray, .init(rawValue: 0), &result) == .success,
              let values = result as? [AnyObject], values.count == names.count else { return nil }
        return values
    }

    /// Never read a textbox value, password, browser document, or a different app's overlay.
    static func safeText(role: String?, subrole: String?, title: String?, description: String?,
                         staticValue: String?) -> String? {
        guard let role, subrole != "AXSecureTextField", roles.contains(role) else { return nil }
        for source in [title, description, role == "AXStaticText" ? staticValue : nil] {
            guard let value = source?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !value.isEmpty, value.count <= 512 else { continue }
            return value
        }
        return nil
    }

    /// Never start a stream or ask for Screen Recording if a checked label
    /// already answers the question with existing Accessibility permission.
    static func withoutCapture() throws -> String? {
        guard AXIsProcessTrusted(), let point = CGEvent(source: nil)?.location else { return nil }
        let focus = SceneFocus.current(allowAXLabel: true)
        if focus == .unavailable || focus == .permission { return nil }
        let scope = try focus.requireWindow()
        guard scope.frame.contains(point) else { throw HandError.actionFailed("Поместите указатель в активное окно") }
        let name = try read(at: point, scope: scope)
        try Task.checkCancellation()
        guard SceneFocus.current(allowAXLabel: true) == focus else { throw HandError.actionFailed("Окно изменилось") }
        return name
    }

    static func read(at point: CGPoint, scope: SceneScope) throws -> String? {
        guard scope.frame.contains(point), AXIsProcessTrusted() else { return nil }
        let app = AXUIElementCreateApplication(scope.pid)
        AXUIElementSetMessagingTimeout(app, 0.08)
        var element: AXUIElement?
        guard AXUIElementCopyElementAtPosition(app, Float(point.x), Float(point.y), &element) == .success,
              let element else { return nil }
        AXUIElementSetMessagingTimeout(element, 0.08)
        var pid: pid_t = 0
        guard AXUIElementGetPid(element, &pid) == .success, pid == scope.pid else { return nil }
        guard let identity = attributes(element, [kAXRoleAttribute, kAXSubroleAttribute, kAXWindowAttribute]),
              let role = identity[0] as? String else { return nil }
        let subrole = identity[1] as? String
        if subrole == "AXSecureTextField" || role == "AXSecureTextField" { throw HandError.actionFailed("Поле пароля закрыто") }
        guard role != "AXTextField" && role != "AXTextArea" else {
            throw HandError.actionFailed("Для защиты данных указатель нужно перенести за пределы поля ввода")
        }
        // A floating panel can belong to the same PID but be a different
        // window. If AX cannot bind the result, fall back to the checked crop.
        guard roles.contains(role), let owner = AXQuick.element(identity[2]),
              let active = AXQuick.element(AXQuick.attr(app, kAXFocusedWindowAttribute as String)),
              CFEqual(owner, active) else { return nil }
        var names = [kAXTitleAttribute as String, kAXDescriptionAttribute as String]
        if role == "AXStaticText" { names.append(kAXValueAttribute as String) }
        guard let values = attributes(element, names) else { return nil }
        return safeText(role: role, subrole: subrole, title: values[0] as? String,
                        description: values[1] as? String, staticValue: values.count > 2 ? values[2] as? String : nil)
    }
}

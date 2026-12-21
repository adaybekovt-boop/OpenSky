import AppKit
import ApplicationServices
import Foundation
import Carbon.HIToolbox

extension SensitiveWindowShield {
    /// The app in front now, for consent binding and the shield.
    public static func systemFrontApp() -> FrontApp? {
        guard let front = NSWorkspace.shared.frontmostApplication else { return nil }
        return FrontApp(pid: front.processIdentifier, bundleID: front.bundleIdentifier,
                        name: front.localizedName ?? front.bundleIdentifier ?? "приложение")
    }

    /// Why the window in front must not be read or typed into, or nil. Cheap: one AX title read and the window list.
    public static func frontRefusal(_ front: FrontApp? = systemFrontApp()) -> String? {
        if IsSecureEventInputEnabled() { return "Включён защищённый ввод" }
        // The cheap checks first: the app itself and the window list. No IPC to the app for those.
        if let r = reason(bundleID: front?.bundleID, appName: front?.name, extraBundles: storedBundles, extraTitles: storedTitles) { return r }
        if let r = systemDialog(in: onScreenOwners()) { return r }
        // The window title needs the app to answer: a busy or hung app gets a quarter of a second, never the
        // system's default of several seconds (this runs on a shared thread, before every guarded step).
        guard let pid = front?.pid, AXIsProcessTrusted() else { return nil }
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.25)
        guard let w = AXQuick.element(AXQuick.attr(app, kAXFocusedWindowAttribute as String)),
              let title = AXQuick.string(w, kAXTitleAttribute as String) else { return nil }
        return reason(bundleID: nil, appName: nil, windowTitle: title, extraTitles: storedTitles + SceneFocus.privateTitles)
    }

    /// Names of the processes that own a window on screen now. Owner names need no Screen Recording permission.
    static func onScreenOwners() -> [String] {
        guard let info = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] else {
            return []
        }
        return info.compactMap { $0[kCGWindowOwnerName as String] as? String }
    }
}

import AppKit
import ApplicationServices
import Foundation

extension SensitiveWindowShield {
    /// The app in front now, for consent binding and the shield.
    public static func systemFrontApp() -> FrontApp? {
        guard let front = NSWorkspace.shared.frontmostApplication else { return nil }
        return FrontApp(pid: front.processIdentifier, bundleID: front.bundleIdentifier,
                        name: front.localizedName ?? front.bundleIdentifier ?? "приложение")
    }

    /// Why the window in front must not be read or typed into, or nil. Cheap: one AX title read and the window list.
    public static func frontRefusal(_ front: FrontApp? = systemFrontApp()) -> String? {
        var title: String?
        if let pid = front?.pid, AXIsProcessTrusted() {
            let app = AXUIElementCreateApplication(pid)
            if let w = AXQuick.element(AXQuick.attr(app, kAXFocusedWindowAttribute as String)) {
                title = AXQuick.string(w, kAXTitleAttribute as String)
            }
        }
        if let r = reason(bundleID: front?.bundleID, appName: front?.name, windowTitle: title,
                          extraBundles: storedBundles, extraTitles: storedTitles) { return r }
        return systemDialog(in: onScreenOwners())
    }

    /// Names of the processes that own a window on screen now. Owner names need no Screen Recording permission.
    static func onScreenOwners() -> [String] {
        guard let info = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] else {
            return []
        }
        return info.compactMap { $0[kCGWindowOwnerName as String] as? String }
    }
}

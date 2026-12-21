import AppKit
import ApplicationServices
import Foundation

/// A script sent to an app that is not answering would hold the main thread (and the «Стоп» button with it) until the Apple Event
/// times out. A quick look first: an app that does not answer a trivial Accessibility request is called hung, and the
/// script is not sent.
public enum AppResponsiveness {
    /// The first app the script targets that is running with a window-capable role and does not answer within `timeout`.
    /// Needs Accessibility; without it nothing is checked (nil). Apps that are not regular apps (System Events and the like) are not checked.
    public static func hungApp(for source: String, timeout: Float = 1.0) -> String? {
        guard AXIsProcessTrusted() else { return nil }
        for name in ScriptTargets.names(in: source) {
            guard let app = NSWorkspace.shared.runningApplications.first(where: {
                $0.activationPolicy == .regular && ($0.localizedName == name || $0.bundleIdentifier == name)
            }), app.isFinishedLaunching, !app.isTerminated else { continue }
            let element = AXUIElementCreateApplication(app.processIdentifier)
            AXUIElementSetMessagingTimeout(element, timeout)
            var value: CFTypeRef?
            let status = AXUIElementCopyAttributeValue(element, kAXRoleAttribute as CFString, &value)
            if status == .cannotComplete { return app.localizedName ?? name }
        }
        return nil
    }
}

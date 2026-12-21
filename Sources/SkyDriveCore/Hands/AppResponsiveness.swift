import AppKit
import ApplicationServices
import Foundation

/// A script sent to an app that is not answering would hold the main thread (and the «Стоп» button with it) until the Apple Event
/// times out. A quick look first: an app that does not answer a trivial Accessibility request is called hung, and the
/// script is not sent.
public enum AppResponsiveness {
    /// How the apps a script targets answered a trivial Accessibility request.
    public enum Health: Sendable, Equatable {
        case fine
        /// Answered, but slowly: the script goes through a watched process instead of holding the main thread.
        case slow(String)
        /// Did not answer in time: the script is not sent.
        case hung(String)
    }

    /// The worst answer among the running apps the script targets. Needs Accessibility; without it nothing is checked (`.fine`).
    /// Apps that are not regular apps (System Events and the like) are not checked.
    public static func health(for source: String, timeout: Float = 1.0, slowAfter: Duration = .milliseconds(250)) -> Health {
        guard AXIsProcessTrusted() else { return .fine }
        var verdict = Health.fine
        for name in ScriptTargets.names(in: source) {
            guard let app = NSWorkspace.shared.runningApplications.first(where: {
                $0.activationPolicy == .regular && ($0.localizedName == name || $0.bundleIdentifier == name)
            }), app.isFinishedLaunching, !app.isTerminated else { continue }
            let element = AXUIElementCreateApplication(app.processIdentifier)
            AXUIElementSetMessagingTimeout(element, timeout)
            var value: CFTypeRef?
            let clock = ContinuousClock()
            let began = clock.now
            let status = AXUIElementCopyAttributeValue(element, kAXRoleAttribute as CFString, &value)
            let shown = app.localizedName ?? name
            if status == .cannotComplete { return .hung(shown) }
            if began.duration(to: clock.now) > slowAfter, verdict == .fine { verdict = .slow(shown) }
        }
        return verdict
    }

    /// The first app the script targets that does not answer within `timeout` (nil when all answer, or without Accessibility).
    public static func hungApp(for source: String, timeout: Float = 1.0) -> String? {
        if case .hung(let name) = health(for: source, timeout: timeout) { return name }
        return nil
    }
}

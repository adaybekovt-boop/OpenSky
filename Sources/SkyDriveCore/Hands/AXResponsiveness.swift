import ApplicationServices
import Foundation

/// A hung app must not hang SkyDrive with it: every Accessibility call gives up after 1.5 s (the system default is
/// about 6 s per call, and a window read makes hundreds of calls).
public enum AXResponsiveness {
    public static let timeoutSeconds: Float = 1.5
    private static let once: Void = {
        AXUIElementSetMessagingTimeout(AXUIElementCreateSystemWide(), timeoutSeconds)
    }()

    /// Sets the global timeout for this process (idempotent).
    public static func configure() { _ = once }

    /// The same limit on one app's element (elements created from it inherit it).
    static func limit(_ appElement: AXUIElement) {
        AXUIElementSetMessagingTimeout(appElement, timeoutSeconds)
    }
}

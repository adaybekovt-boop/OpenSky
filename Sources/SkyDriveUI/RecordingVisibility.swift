import AppKit

/// Demo mode: whether the island, cards, Stop and the agent pointer show up in screen recordings.
/// Off by default. The agent's own screenshots never contain these windows either way:
/// `ScreenCapture` excludes this app with a ScreenCaptureKit filter, independent of `sharingType`.
@MainActor
public enum RecordingVisibility {
    static let key = "skydrive.ui.visibleInRecordings"
    private static let windows = NSHashTable<NSWindow>.weakObjects()

    public static var stored: Bool {
        get { UserDefaults.standard.bool(forKey: key) }
        set {
            UserDefaults.standard.set(newValue, forKey: key)
            for w in windows.allObjects { w.sharingType = sharingType }
        }
    }

    static var sharingType: NSWindow.SharingType { stored ? .readOnly : .none }

    /// Every overlay window registers once at creation; later toggles reach it too.
    static func register(_ window: NSWindow) {
        windows.add(window)
        window.sharingType = sharingType
    }
}

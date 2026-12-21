import ApplicationServices
import Foundation

/// Apps which support Accessibility tell us straight away about a window or
/// document switch. Apps with no notifications still have the frame/focus guard.
/// No field values, key presses or text are requested by this observer.
@MainActor
final class SceneWindowWatch {
    private static weak var active: SceneWindowWatch?
    private var setup: Task<Void, Never>?
    private var registration: Registration?
    private var changed: (() -> Void)?

    func start(pid: pid_t, changed: @escaping @MainActor () -> Void) {
        stop()
        guard AXIsProcessTrusted() else { return }
        self.changed = changed
        setup = Task { [weak self] in
            // A hung app cannot stall the main thread or audio capture. An old
            // registration is never attached after its stream has been retired.
            let registration = await Task.detached(priority: .utility) { Registration.make(pid) }.value
            guard let self, !Task.isCancelled, let registration else { return }
            self.registration = registration
            Self.active = self
            CFRunLoopAddSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(registration.observer), .commonModes)
        }
    }

    func stop() {
        setup?.cancel()
        setup = nil
        if Self.active === self { Self.active = nil }
        if let registration {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(registration.observer), .commonModes)
        }
        // The observer owns its subscriptions. Releasing it avoids synchronous
        // remove-notification messages to an app that might already be gone.
        registration = nil
        changed = nil
    }

    private static func receive(_ source: ObjectIdentifier) {
        guard let active, let registration = active.registration,
              ObjectIdentifier(registration.observer) == source else { return }
        active.changed?()
    }

    /// Constructed on the registration queue, passed once to the main run loop.
    /// The callback checks the observer identity and uses no unretained refcon.
    private final class Registration: @unchecked Sendable {
        let observer: AXObserver
        init(_ observer: AXObserver) { self.observer = observer }

        static func make(_ pid: pid_t) -> Registration? {
            let callback: AXObserverCallback = { observer, _, _, _ in
                let id = ObjectIdentifier(observer)
                MainActor.assumeIsolated { SceneWindowWatch.receive(id) }
            }
            var observer: AXObserver?
            guard AXObserverCreate(pid, callback, &observer) == .success, let observer else { return nil }
            let app = AXUIElementCreateApplication(pid)
            AXUIElementSetMessagingTimeout(app, 0.08)
            var added = AXObserverAddNotification(observer, app, kAXFocusedWindowChangedNotification as CFString, nil) == .success
            if let window = AXQuick.element(AXQuick.attr(app, kAXFocusedWindowAttribute as String)) {
                AXUIElementSetMessagingTimeout(window, 0.08)
                if AXObserverAddNotification(observer, window, kAXTitleChangedNotification as CFString, nil) == .success {
                    added = true
                }
            }
            return added ? Registration(observer) : nil
        }
    }
}

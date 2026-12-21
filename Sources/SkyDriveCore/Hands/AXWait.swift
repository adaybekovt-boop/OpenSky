import ApplicationServices
import Foundation

/// Waits for one Accessibility notification instead of sleeping a fixed time: the step goes on the moment the app
/// has drawn the change (a pasted value, a new window), and gives up after a short limit.
/// Armed before the action that causes the notification, so it cannot be missed. Lives on the main run loop.
// Not Sendable on its own: it holds an AXObserver and an AXUIElement (Core Foundation objects) and is used from the main run loop only.
final class AXNotificationWait: @unchecked Sendable {
    private var observer: AXObserver?
    private var element: AXUIElement?
    private var names: [String] = []
    private var fired = false
    private var waiter: CheckedContinuation<Bool, Never>?
    private var retained: Unmanaged<AXNotificationWait>?

    private init() {}

    /// Subscribes to `names` on `element` of process `pid`. nil when the app does not let itself be observed.
    @MainActor
    static func arm(_ names: [String], element: AXUIElement, pid: pid_t) -> AXNotificationWait? {
        let w = AXNotificationWait()
        var obs: AXObserver?
        let callback: AXObserverCallback = { _, _, _, refcon in
            guard let refcon else { return }
            Unmanaged<AXNotificationWait>.fromOpaque(refcon).takeUnretainedValue().fire()
        }
        guard AXObserverCreate(pid, callback, &obs) == .success, let obs else { return nil }
        let ref = Unmanaged.passRetained(w)
        var added: [String] = []
        for n in names where AXObserverAddNotification(obs, element, n as CFString, ref.toOpaque()) == .success { added.append(n) }
        guard !added.isEmpty else { ref.release(); return nil }
        w.observer = obs
        w.element = element
        w.names = added
        w.retained = ref
        CFRunLoopAddSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(obs), .defaultMode)
        return w
    }

    /// Armed on the main thread from any context.
    static func armed(_ names: [String], element: AXUIElement, pid: pid_t) async -> AXNotificationWait? {
        let box = ElementBox(element: element)
        return await MainActor.run { arm(names, element: box.element, pid: pid) }
    }

    /// AXUIElement is not Sendable; it is only handed to the main thread here and used there.
    private struct ElementBox: @unchecked Sendable { let element: AXUIElement }

    /// Not going to wait after all: unsubscribe.
    func cancel() {
        DispatchQueue.main.async { self.finish(false); self.cleanUp() }
    }

    /// True when the notification came (before or during the wait), false after `timeout`. Always cleans up.
    func wait(timeout: Duration) async -> Bool {
        let ms = Int(timeout.components.seconds) * 1000 + Int(timeout.components.attoseconds / 1_000_000_000_000_000)
        return await withCheckedContinuation { (cont: CheckedContinuation<Bool, Never>) in
            DispatchQueue.main.async {
                if self.fired {
                    self.cleanUp()
                    cont.resume(returning: true)
                    return
                }
                self.waiter = cont
                DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(max(0, ms))) { self.finish(false) }
            }
        }
    }

    /// Main thread only (the observer's run loop source and the timers are on it).
    private func fire() {
        fired = true
        finish(true)
    }

    private func finish(_ ok: Bool) {
        guard let w = waiter else { return }
        waiter = nil
        cleanUp()
        w.resume(returning: ok)
    }

    private func cleanUp() {
        guard let obs = observer else { return }
        if let element { for n in names { AXObserverRemoveNotification(obs, element, n as CFString) } }
        CFRunLoopRemoveSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(obs), .defaultMode)
        observer = nil
        element = nil
        let r = retained
        retained = nil
        r?.release()
    }
}

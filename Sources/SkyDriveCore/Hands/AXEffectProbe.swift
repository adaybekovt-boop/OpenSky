import AppKit
import ApplicationServices
import Foundation

public enum KeyEffect: Sendable, Equatable {
    case confirmed(String)      // an accessibility notification came from the app: focus, window, value, title, menu
    case noEffect               // the app was listened to and said nothing
    case unverifiable           // no Accessibility permission: the keys went out unchecked
}

/// Tier 4 is blind by nature: keys go out and nobody says whether anything happened. The probe listens to the front app's
/// accessibility notifications around the action and reports whether it reacted.
enum AXEffectProbe {
    static let notifications: [String] = [
        kAXFocusedUIElementChangedNotification, kAXFocusedWindowChangedNotification, kAXMainWindowChangedNotification,
        kAXValueChangedNotification, kAXTitleChangedNotification, kAXWindowCreatedNotification, kAXWindowMovedNotification,
        kAXWindowResizedNotification, kAXWindowMiniaturizedNotification, kAXMenuOpenedNotification, kAXMenuClosedNotification,
        kAXSelectedTextChangedNotification, kAXUIElementDestroyedNotification, kAXSelectedChildrenChangedNotification,
    ]

    final class Hit: @unchecked Sendable {
        private let lock = NSLock()
        private var name: String?
        func set(_ n: String) { lock.lock(); if name == nil { name = n }; lock.unlock() }
        var value: String? { lock.lock(); defer { lock.unlock() }; return name }
    }

    /// Runs `action` while listening to `pid`; waits up to `timeoutMs` for a reaction.
    static func observe(pid: pid_t?, timeoutMs: Int = 350, during action: @escaping @Sendable () -> Void) async -> KeyEffect {
        guard AXIsProcessTrusted(), let pid else {
            action()
            return .unverifiable
        }
        return await withCheckedContinuation { cont in
            DispatchQueue.global(qos: .userInitiated).async {
                let hit = Hit()
                var observer: AXObserver?
                let callback: AXObserverCallback = { _, _, notification, refcon in
                    guard let refcon else { return }
                    Unmanaged<Hit>.fromOpaque(refcon).takeUnretainedValue().set(notification as String)
                }
                guard AXObserverCreate(pid, callback, &observer) == .success, let observer else {
                    action()
                    cont.resume(returning: .unverifiable)
                    return
                }
                let app = AXUIElementCreateApplication(pid)
                let ref = Unmanaged.passUnretained(hit).toOpaque()
                var added: [String] = []
                for n in notifications where AXObserverAddNotification(observer, app, n as CFString, ref) == .success { added.append(n) }
                guard !added.isEmpty else {
                    action()
                    cont.resume(returning: .unverifiable)
                    return
                }
                let source = AXObserverGetRunLoopSource(observer)
                let loop = CFRunLoopGetCurrent()
                CFRunLoopAddSource(loop, source, .defaultMode)
                action()
                let deadline = Date().addingTimeInterval(Double(timeoutMs) / 1000)
                while Date() < deadline, hit.value == nil { CFRunLoopRunInMode(.defaultMode, 0.02, true) }
                CFRunLoopRemoveSource(loop, source, .defaultMode)
                for n in added { AXObserverRemoveNotification(observer, app, n as CFString) }
                if let n = hit.value { cont.resume(returning: .confirmed(n)) } else { cont.resume(returning: .noEffect) }
            }
        }
    }

    /// The app that receives the keys: the one named in the op, or the front one.
    static func targetPID(_ op: OpCall) -> pid_t? {
        if let id = op.args["app"], !id.isEmpty, let r = NSRunningApplication.runningApplications(withBundleIdentifier: id).first { return r.processIdentifier }
        return NSWorkspace.shared.frontmostApplication?.processIdentifier
    }
}

/// When a button cannot be found by name, many of them have a shortcut. Tier 3 fails, tier 4 presses the shortcut.
public enum FallbackTable {
    static let table: [(labels: [String], combo: String)] = [
        (["закрыть", "close", "закрыть окно", "close window"], "cmd+w"),
        (["новая вкладка", "new tab", "открыть новую вкладку"], "cmd+t"),
        (["новое окно", "new window"], "cmd+n"),
        (["сохранить", "save"], "cmd+s"),
        (["найти", "find", "поиск", "search"], "cmd+f"),
        (["копировать", "copy"], "cmd+c"),
        (["вставить", "paste"], "cmd+v"),
        (["вырезать", "cut"], "cmd+x"),
        (["отменить", "undo"], "cmd+z"),
        (["повторить", "redo"], "cmd+shift+z"),
        (["выбрать все", "select all"], "cmd+a"),
        (["печать", "print", "напечатать"], "cmd+p"),
        (["обновить", "reload", "refresh", "перезагрузить страницу"], "cmd+r"),
        (["свернуть", "minimize"], "cmd+m"),
        (["новая папка", "new folder"], "cmd+shift+n"),
        (["увеличить", "zoom in"], "cmd+equal"),
        (["уменьшить", "zoom out"], "cmd+minus"),
        (["отмена", "cancel"], "escape"),
        (["настройки", "preferences", "settings"], "cmd+comma"),
    ]

    public static func shortcut(forLabel label: String) -> String? {
        let l = FuzzyMatcher.normalize(label)
        guard !l.isEmpty else { return nil }
        return table.first { $0.labels.contains(l) }?.combo
    }
}

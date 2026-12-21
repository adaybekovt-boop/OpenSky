import Carbon
import Foundation

/// Global hotkey registration via Carbon `RegisterEventHotKey` (default: Option+Space).
/// Does not require Input Monitoring permission.
// Not Sendable on its own: it holds Carbon event handler references; they are touched on the main thread only.
public final class GlobalHotKey: @unchecked Sendable {
    public private(set) var isRegistered = false
    private var hotKeyRef: EventHotKeyRef?
    private var handlerRef: EventHandlerRef?
    private let onTrigger: @Sendable () -> Void
    /// The key let go (push-to-talk). nil ⇒ only presses are delivered.
    private let onRelease: (@Sendable () -> Void)?

    public init(
        keyCode: UInt32 = UInt32(kVK_Space),
        modifiers: UInt32 = UInt32(optionKey),
        onTrigger: @escaping @Sendable () -> Void,
        onRelease: (@Sendable () -> Void)? = nil
    ) {
        self.onTrigger = onTrigger
        self.onRelease = onRelease
        register(keyCode: keyCode, modifiers: modifiers)
    }

    deinit {
        if let hotKeyRef {
            UnregisterEventHotKey(hotKeyRef)
        }
        if let handlerRef {
            RemoveEventHandler(handlerRef)
        }
    }

    private func register(keyCode: UInt32, modifiers: UInt32) {
        var eventTypes = [
            EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed)),
            EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyReleased)),
        ]

        let selfPtr = Unmanaged.passUnretained(self).toOpaque()
        let callback: EventHandlerUPP = { _, event, userData in
            guard let userData else { return noErr }
            let instance = Unmanaged<GlobalHotKey>.fromOpaque(userData).takeUnretainedValue()
            if let event, GetEventKind(event) == UInt32(kEventHotKeyReleased) {
                instance.onRelease?()
            } else {
                instance.onTrigger()
            }
            return noErr
        }

        guard InstallEventHandler(
            GetApplicationEventTarget(),
            callback,
            2,
            &eventTypes,
            selfPtr,
            &handlerRef
        ) == noErr else { return }

        let hotKeyID = EventHotKeyID(signature: OSType(0x534B4452), id: 1) // 'SKDR'
        isRegistered = RegisterEventHotKey(
            keyCode,
            modifiers,
            hotKeyID,
            GetApplicationEventTarget(),
            0,
            &hotKeyRef
        ) == noErr
    }
}

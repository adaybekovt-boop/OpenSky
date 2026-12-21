import AppKit
import CoreGraphics
import SkyDriveCore

/// Listens (never changes anything) to the keyboard and mouse while the agent works:
///  • Esc Esc stops everything at once;
///  • any real key or mouse event from the user pauses the agent (`UserActivityGate`).
/// Events SkyDrive posts itself carry `SyntheticEvent.marker` and are ignored. The tap lives only while a run is going,
/// and Input Monitoring is asked for the first time it is needed, not before.
@MainActor
public final class StopMonitor {
    public enum Status: Sendable, Equatable { case stopped, running, needsPermission }

    public let gate: UserActivityGate
    public var onDoubleEsc: (@MainActor () -> Void)?
    public private(set) var status: Status = .stopped

    private var tap: CFMachPort?
    private var source: CFRunLoopSource?
    private var detector = DoubleTapDetector(interval: 1.0)

    public init(gate: UserActivityGate = UserActivityGate()) { self.gate = gate }

    public static var hasPermission: Bool { CGPreflightListenEventAccess() }

    /// Starts listening. With `requestPermission` the system prompt for Input Monitoring may appear (once, on first need).
    @discardableResult
    public func start(requestPermission: Bool) -> Status {
        guard tap == nil else { return status }
        if !CGPreflightListenEventAccess() {
            if requestPermission { _ = CGRequestListenEventAccess() }
            if !CGPreflightListenEventAccess() { status = .needsPermission; return status }
        }
        let types: [CGEventType] = [.keyDown, .leftMouseDown, .rightMouseDown, .otherMouseDown, .mouseMoved, .leftMouseDragged, .scrollWheel]
        var mask: CGEventMask = 0
        for t in types { mask |= (1 << CGEventMask(t.rawValue)) }
        let callback: CGEventTapCallBack = { _, type, event, refcon in
            guard let refcon else { return Unmanaged.passUnretained(event) }
            let monitor = Unmanaged<StopMonitor>.fromOpaque(refcon).takeUnretainedValue()
            // The tap is attached to the main run loop, so this runs on the main thread.
            MainActor.assumeIsolated { monitor.handle(type: type, event: event) }
            return Unmanaged.passUnretained(event)
        }
        guard let port = CGEvent.tapCreate(
            tap: .cgSessionEventTap, place: .headInsertEventTap, options: .listenOnly,
            eventsOfInterest: mask, callback: callback, userInfo: Unmanaged.passUnretained(self).toOpaque()
        ) else { status = .needsPermission; return status }
        let src = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, port, 0)
        CFRunLoopAddSource(CFRunLoopGetMain(), src, .commonModes)
        CGEvent.tapEnable(tap: port, enable: true)
        tap = port; source = src; status = .running
        detector = DoubleTapDetector(interval: 1.0)
        return status
    }

    public func stop() {
        if let src = source { CFRunLoopRemoveSource(CFRunLoopGetMain(), src, .commonModes) }
        if let t = tap { CGEvent.tapEnable(tap: t, enable: false) }
        tap = nil; source = nil
        status = .stopped
    }

    /// One real key or mouse event. Also the entry point the tests use.
    func handle(type: CGEventType, event: CGEvent) {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            if let t = tap { CGEvent.tapEnable(tap: t, enable: true) }
            return
        }
        if SyntheticEvent.isOurs(event) { return }
        gate.touch()
        guard type == .keyDown else { return }
        if event.getIntegerValueField(.keyboardEventAutorepeat) != 0 { return }   // a held Esc is not two presses
        feedKey(code: event.getIntegerValueField(.keyboardEventKeycode), at: ProcessInfo.processInfo.systemUptime)
    }

    /// Key press → detector. Esc (53) twice in a row stops the agent.
    public func feedKey(code: Int64, at time: TimeInterval) {
        if code == 53 {
            if detector.press(at: time) { onDoubleEsc?() }
        } else {
            detector.otherKey()
        }
    }
}

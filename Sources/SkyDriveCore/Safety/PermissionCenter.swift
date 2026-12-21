import AppKit
import ApplicationServices
import AVFoundation
import CoreGraphics
import Foundation

public enum PermissionKind: Hashable, Sendable {
    case accessibility, microphone, screenRecording, inputMonitoring
    case automation(String)    // bundle id of the app to be scripted

    public var title: String {
        switch self {
        case .accessibility: return "Универсальный доступ"
        case .microphone: return "Микрофон"
        case .screenRecording: return "Запись экрана"
        case .inputMonitoring: return "Мониторинг ввода"
        case .automation: return "Автоматизация"
        }
    }

    /// What it is for, in the words shown next to the request.
    public var purpose: String {
        switch self {
        case .accessibility: return "Нажимать кнопки и пункты меню в других приложениях"
        case .microphone: return "Слышать команды"
        case .screenRecording: return "Читать окно по команде и при включённом зрении"
        case .inputMonitoring: return "Остановка двойным Esc"
        case .automation(let id): return "Управлять приложением \(id)"
        }
    }

    /// The card carries only the title; this brings the kind back for «Открыть».
    public static func kind(forTitle t: String) -> PermissionKind? {
        [.accessibility, .microphone, .screenRecording, .inputMonitoring].first { $0.title == t }
    }

    public var settingsURL: URL? {
        let pane: String
        switch self {
        case .accessibility: pane = "Privacy_Accessibility"
        case .microphone: pane = "Privacy_Microphone"
        case .screenRecording: pane = "Privacy_ScreenCapture"
        case .inputMonitoring: pane = "Privacy_ListenEvent"
        case .automation: pane = "Privacy_Automation"
        }
        return URL(string: "x-apple.systempreferences:com.apple.preference.security?\(pane)")
    }
}

public enum PermissionStatus: String, Sendable { case granted, denied, notAsked }

/// Permissions one at a time and only when a step needs them. A refusal is not asked about again for a while:
/// the step fails with a clear line and the card says where to switch it on. Nothing is worked around.
public actor PermissionCenter {
    public static let shared = PermissionCenter()

    /// Off unless the app switches it on at launch: tests and the bench must never open a system dialog.
    public nonisolated(unsafe) static var promptsEnabled: Bool = false

    /// How long a refused permission is left alone before the next request.
    public var coolDown: TimeInterval = 600
    private var asked: [PermissionKind: Date] = [:]
    private var busy = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    public init() {}

    // MARK: status (no prompts)

    /// Tests pretend that a permission is on or off (nil ⇒ ask the system). The app never sets it.
    public nonisolated(unsafe) static var statusOverride: (@Sendable (PermissionKind) -> PermissionStatus?)?

    public nonisolated func status(_ kind: PermissionKind) -> PermissionStatus {
        if let forced = Self.statusOverride?(kind) { return forced }
        switch kind {
        case .accessibility:
            return AXIsProcessTrusted() ? .granted : .denied
        case .microphone:
            switch AVCaptureDevice.authorizationStatus(for: .audio) {
            case .authorized: return .granted
            case .notDetermined: return .notAsked
            default: return .denied
            }
        case .screenRecording:
            return CGPreflightScreenCaptureAccess() ? .granted : .denied
        case .inputMonitoring:
            return CGPreflightListenEventAccess() ? .granted : .denied
        case .automation(let id):
            return Self.automationStatus(id, ask: false)
        }
    }

    public static func automationStatus(_ bundleID: String, ask: Bool) -> PermissionStatus {
        guard NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).first != nil else { return .notAsked }
        let target = NSAppleEventDescriptor(bundleIdentifier: bundleID)
        guard let desc = target.aeDesc else { return .notAsked }
        let r = AEDeterminePermissionToAutomateTarget(desc, typeWildCard, typeWildCard, ask)
        switch Int(r) {
        case 0: return .granted
        case -1743: return .denied
        default: return .notAsked
        }
    }

    // MARK: asking

    /// Returns the status after the request. The system prompt appears at most once per `coolDown`, and never two at once.
    @discardableResult
    public func ensure(_ kind: PermissionKind, reason: String, events: (any AgentEventSink)? = nil) async -> PermissionStatus {
        let now = status(kind)
        if now == .granted { return .granted }
        await takeTurn()
        defer { giveTurn() }
        guard !Task.isCancelled else { return now }
        if status(kind) == .granted { return .granted }
        if let last = asked[kind], Date().timeIntervalSince(last) < coolDown {
            return status(kind)
        }
        asked[kind] = Date()
        events?.emit(.permissionNeeded(title: kind.title, reason: reason))
        guard !Task.isCancelled, Self.promptsEnabled, Self.statusOverride?(kind) == nil else { return status(kind) }
        switch kind {
        case .accessibility:
            _ = AXIsProcessTrustedWithOptions(["AXTrustedCheckOptionPrompt": true] as CFDictionary)
        case .microphone:
            _ = await AVCaptureDevice.requestAccess(for: .audio)
        case .screenRecording:
            _ = CGRequestScreenCaptureAccess()
        case .inputMonitoring:
            _ = CGRequestListenEventAccess()
        case .automation(let id):
            _ = Self.automationStatus(id, ask: true)
        }
        return status(kind)
    }

    public nonisolated func openSettings(_ kind: PermissionKind) {
        if let url = kind.settingsURL { NSWorkspace.shared.open(url) }
    }

    /// Forget past refusals (the user switched something on and wants it tried again).
    public func resetAsked() { asked.removeAll() }

    private func takeTurn() async {
        if busy { await withCheckedContinuation { waiters.append($0) } } else { busy = true }
    }

    private func giveTurn() {
        if waiters.isEmpty { busy = false } else { waiters.removeFirst().resume() }
    }
}

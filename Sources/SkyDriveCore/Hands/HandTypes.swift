import CoreGraphics
import Foundation

public enum HandTier: Int, Codable, Sendable, CaseIterable {
    case urlAndWorkspace = 1
    case appScript = 2
    case accessibility = 3
    case keyEvents = 4
    case screenshotModel = 5
}

public enum HandError: Error, LocalizedError, Sendable, Equatable {
    case accessibilityPermissionDenied
    case appNotFound(String)
    case invalidURL(String)
    case scriptFailed(String)
    case noActiveWindow
    case elementNotFound(String)
    case actionFailed(String)
    case cancelled
    case permissionRequired(String)
    case unsupported(String)

    public var errorDescription: String? {
        switch self {
        case .accessibilityPermissionDenied:
            return "Нет доступа к Универсальному доступу (Accessibility). Выдайте право в Системные настройки → Конфиденциальность и безопасность → Универсальный доступ."
        case .appNotFound(let name):
            return "Приложение не найдено: \(name)"
        case .invalidURL(let raw):
            return "Некорректный URL: \(raw)"
        case .scriptFailed(let msg):
            return "Ошибка AppleScript: \(msg)"
        case .noActiveWindow:
            return "Активное окно не найдено"
        case .elementNotFound(let query):
            return "Элемент не найден: \(query)"
        case .actionFailed(let msg):
            return "Не удалось выполнить действие: \(msg)"
        case .cancelled:
            return "Выполнение остановлено"
        case .permissionRequired(let what):
            return "Нужно разрешение: \(what)"
        case .unsupported(let what):
            return what
        }
    }
}

/// Opt-in OS evidence, separate from a legacy handler's success/visibleConfirmed flag.
public enum VisualEvidence: String, Sendable {
    case targetActive = "workspace_target_active" // not proof that a URL has finished rendering
    case accessibilityEvent = "ax_effect_notification"
}

public struct HandActionResult: Sendable {
    public let tier: HandTier
    public let summary: String
    public let visibleConfirmed: Bool
    public let visualEvidence: VisualEvidence?
    public let detail: String?
    public let snapshot: WindowSnapshot?
    /// Text answer for the panel (clipboard contents, time, battery, …).
    public let reply: String?
    /// Screen rect (global, top-left origin) of what was acted on, for the overlay highlight.
    public let target: CGRect?
    /// A reduced screenshot for the model (tier 5 only).
    public let image: ScreenImage?
    /// How to take this step back (UndoCenter); nil when it cannot be or need not be.
    public var undo: UndoRecord?
    /// The answer is pinned on screen as a sticker (next to `near`, or under the island) instead of a short note.
    public var pin: StickerPin?
    /// A written text (a prompt, a letter) or a long answer: shown as a note, never cut into a sticker.
    public var keepNote = false
    // Local references are not serialized into prompts, logs or cached plans.
    var pendingElement: ElementEffect?
    var readObservation: ObservedWindow?
    var timerID: Int?
    var recentFiles: [URL] = []
    var weatherCity: String?

    public init(
        tier: HandTier,
        summary: String,
        visibleConfirmed: Bool = true,
        visualEvidence: VisualEvidence? = nil,
        detail: String? = nil,
        snapshot: WindowSnapshot? = nil,
        reply: String? = nil,
        target: CGRect? = nil,
        image: ScreenImage? = nil
    ) {
        self.image = image
        self.reply = reply
        self.target = target
        self.tier = tier
        self.summary = summary
        self.visibleConfirmed = visibleConfirmed
        self.visualEvidence = visualEvidence
        self.detail = detail
        self.snapshot = snapshot
    }

    /// The same result, with the way back attached.
    public func withUndo(_ u: UndoRecord?) -> HandActionResult {
        var r = self
        r.undo = u
        return r
    }
}

/// Where a pinned answer goes: next to the element it is about (global rect, origin top-left), or under the island (nil).
public struct StickerPin: Sendable, Equatable {
    public let near: CGRect?
    public init(near: CGRect?) { self.near = near }
}

import Foundation

public enum HandTier: Int, Codable, Sendable, CaseIterable {
    case urlAndWorkspace = 1
    case appScript = 2
    case accessibility = 3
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
        }
    }
}

public struct HandActionResult: Sendable {
    public let tier: HandTier
    public let summary: String
    public let visibleConfirmed: Bool
    public let detail: String?
    public let snapshot: WindowSnapshot?

    public init(
        tier: HandTier,
        summary: String,
        visibleConfirmed: Bool = true,
        detail: String? = nil,
        snapshot: WindowSnapshot? = nil
    ) {
        self.tier = tier
        self.summary = summary
        self.visibleConfirmed = visibleConfirmed
        self.detail = detail
        self.snapshot = snapshot
    }
}

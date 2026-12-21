import Foundation
import SkyDriveCore

public enum IslandTone: Equatable, Sendable { case idle, listening, working, slow, waiting, success, neutral, failure }

/// How the mascot holds itself.
public enum OrbMood: Equatable, Sendable { case idle, listening, thinking, working, slow, waiting, error, done }

/// Motion rules: something repeats only while something is going on, and nothing does with «Уменьшить движение».
public enum Motion {
    public static func loops(_ mood: OrbMood, reduced: Bool) -> Bool {
        guard !reduced else { return false }
        switch mood {
        case .listening, .thinking, .working, .slow: return true
        case .idle, .waiting, .error, .done: return false
        }
    }

    /// One gesture, then rest: a tilt for a question, a hop for done, a shake for an error.
    public static func gestures(_ mood: OrbMood, reduced: Bool) -> Bool {
        !reduced && (mood == .waiting || mood == .error || mood == .done)
    }

    /// Length of a transition between island states.
    public static func transition(reduced: Bool) -> Double { reduced ? 0 : 0.16 }
}

/// What the island says and offers, from the one session state.
public struct IslandContent: Equatable, Sendable {
    /// One clear status, always present.
    public let status: String
    public let tone: IslandTone
    public let showsStop: Bool
    public let showsField: Bool
    /// «2/4» while a plan with several steps runs.
    public let step: String?
    public let mood: OrbMood

    public static let ready = "Готов к команде"

    public static func make(session: SessionState, stepCaption: String? = nil, stepIndex: Int = 0, stepTotal: Int = 0,
                            connectionSlow: Bool = false, result: ResultPresentation? = nil,
                            engineBusy: Bool = false) -> IslandContent {
        func content(_ status: String, _ tone: IslandTone, stop: Bool = false, field: Bool = false, step: String? = nil,
                     mood: OrbMood? = nil) -> IslandContent {
            IslandContent(status: status, tone: tone, showsStop: stop, showsField: field, step: step, mood: mood ?? Self.mood(of: tone))
        }
        switch session {
        case .idle:
            if engineBusy { return content("Выполняю", .working, stop: true) }
            guard let result else { return content(ready, .idle, field: true) }
            return content(result.title, tone(of: result.kind), field: true)
        case .startingMic:
            return content("Включаю микрофон", .listening, stop: engineBusy)
        case .listening:
            return content("Слушаю", .listening, stop: engineBusy)
        case .routing:
            return content("Разбираю команду", .working, stop: true)
        case .executing(thinking: true):
            return connectionSlow ? content("Модель отвечает медленно", .slow, stop: true)
                : content("Думаю", .working, stop: true, mood: .thinking)
        case .executing(thinking: false):
            let caption = stepCaption?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let step = stepTotal > 1 ? "\(min(stepIndex + 1, stepTotal))/\(stepTotal)" : nil
            return content(caption.isEmpty ? "Выполняю" : caption, .working, stop: true, step: step)
        case .awaitingConfirmation(let listening):
            return content(listening ? "Скажите «да» или «нет»" : "Нужно подтверждение", .waiting, stop: true)
        case .stopping:
            return content("Останавливаю", .neutral, stop: true)
        case .error(let message):
            if let result, result.kind == .failed || result.kind == .partial { return content(result.title, .failure, field: true) }
            return content(short(message), .failure, field: true)
        }
    }

    static func mood(of tone: IslandTone) -> OrbMood {
        switch tone {
        case .idle, .neutral: return .idle
        case .listening: return .listening
        case .working: return .working
        case .slow: return .slow
        case .waiting: return .waiting
        case .success: return .done
        case .failure: return .error
        }
    }

    static func tone(of kind: ResultKind) -> IslandTone {
        switch kind {
        case .done, .answer, .draft: return .success
        case .preview, .unverified, .stopped, .declined, .needsYes: return .neutral
        case .partial, .failed: return .failure
        }
    }

    static func short(_ message: String) -> String {
        let first = message.split(whereSeparator: { $0 == "." || $0 == "\n" }).first.map(String.init) ?? message
        let text = first.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.isEmpty { return "Не выполнено" }
        return text.count <= 48 ? text : String(text.prefix(46)) + "…"
    }
}

import Foundation
import SkyDriveCore

/// One finished step, as far as the screen needs to know it.
public struct StepFact: Equatable, Sendable {
    public var summary: String
    /// Core's own `visibleConfirmed`.
    public var confirmed: Bool
    /// The system reported the effect (`visualEvidence`).
    public var observed: Bool
    /// Done with synthetic key or pointer events.
    public var keyEvents: Bool

    public init(summary: String, confirmed: Bool = true, observed: Bool = false, keyEvents: Bool = false) {
        self.summary = summary
        self.confirmed = confirmed
        self.observed = observed
        self.keyEvents = keyEvents
    }
}

/// A finished run, reduced to what decides how it is shown.
public struct RunFacts: Equatable, Sendable {
    public var status: TraceStatus
    /// Operation names of every step the plan had.
    public var planned: [String]
    public var results: [StepFact]
    public var reply: String?
    public var summary: String?
    /// The plain words for a run that did not succeed (`StatusLine`).
    public var statusText: String

    public init(status: TraceStatus, planned: [String], results: [StepFact], reply: String? = nil,
                summary: String? = nil, statusText: String = "") {
        self.status = status
        self.planned = planned
        self.results = results
        self.reply = reply
        self.summary = summary
        self.statusText = statusText
    }
}

public enum ResultKind: Equatable, Sendable {
    /// The effect is confirmed.
    case done
    /// Nothing to act on: the text is the result.
    case answer
    /// A letter or a message is written and not sent.
    case draft
    /// «Пробный запуск»: nothing was done.
    case preview
    /// Done as far as SkyDrive could send it; the effect is not checked.
    case unverified
    case partial, failed, stopped, declined, needsYes
}

/// The one result shown in the island, on the card and in the sound.
public struct ResultPresentation: Equatable, Sendable {
    public let kind: ResultKind
    /// One short line for the island.
    public let title: String
    /// Selectable text under it: the answer, what was done, or what went wrong.
    public let detail: String?

    public init(kind: ResultKind, title: String, detail: String? = nil) {
        self.kind = kind
        self.title = title
        self.detail = detail
    }

    public static let stoppedByUser = ResultPresentation(kind: .stopped, title: "Остановлено")

    /// The terminal sound. Only a confirmed result sounds like success.
    public var cue: SoundCue? {
        switch kind {
        case .done, .draft: return .done
        case .failed, .partial: return .error
        case .answer, .preview, .unverified, .stopped, .declined, .needsYes: return nil
        }
    }

    /// Operations that only read or talk: their result is the answer, there is no effect to check.
    static let readOnly: Set<String> = [
        "agent.ask", "agent.consent", "agent.help", "app.frontmost", "app.list_running", "appearance.get", "ax.observe",
        "ax.snapshot", "br.page.read", "br.tab.info", "br.tabs.list", "bright.get", "calc.eval", "clip.read", "clip.search",
        "convert.unit", "display.count", "fs.recent", "fs.selection_info", "info.get", "media.now_playing", "menu.list",
        "random.roll", "reply", "say", "schedule.read", "sel.read", "sys.context", "sys.diagnose", "sys.notifications",
        "time.in_city", "timer.status", "vol.get", "weather.get", "wifi.status", "win.list",
    ]
    /// Operations that press or type into another app: macOS accepting the event does not show that it worked.
    static let unobservedInput: Set<String> = [
        "ax.click_find", "ax.click_name", "ax.click_ref", "keys.click_at", "keys.press", "keys.scroll", "keys.type",
        "media.control", "menu.click", "sel.append", "sel.replace", "sel.undo", "text.paste",
    ]
    static let drafts: Set<String> = ["mail.compose", "msg.compose"]

    public static func make(_ facts: RunFacts) -> ResultPresentation {
        let summaries = facts.results.map { tidy($0.summary) }.filter { !$0.isEmpty }
        let effects = facts.planned.filter { !readOnly.contains($0) }
        let summaryText = facts.summary ?? ""

        if facts.status == .succeeded, summaryText.hasPrefix("Пробный запуск") {
            let lines = summaryText.drop { $0 != ":" }.dropFirst()
                .components(separatedBy: "; ").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
            return ResultPresentation(kind: .preview, title: "Пробный запуск: ничего не сделано",
                                      detail: lines.isEmpty ? nil : lines.joined(separator: "\n"))
        }

        switch facts.status {
        case .cancelled:
            let declined = summaryText.hasPrefix("Не подтверждено")
            let did = summaries.isEmpty || effects.isEmpty ? nil : "Уже сделано: " + summaries.joined(separator: "; ")
            return ResultPresentation(kind: declined ? .declined : .stopped,
                                      title: facts.statusText.isEmpty ? "Остановлено" : facts.statusText, detail: did)
        case .requiresConfirmation:
            return ResultPresentation(kind: .needsYes, title: "Нужно ваше «да»", detail: facts.summary)
        case .failed, .running:
            let why = facts.statusText.isEmpty ? "Не выполнено" : facts.statusText
            if !summaries.isEmpty, !effects.isEmpty {
                return ResultPresentation(kind: .partial, title: "Выполнено не всё",
                                          detail: "Сделано: " + summaries.joined(separator: "; ") + "\n" + why)
            }
            return ResultPresentation(kind: .failed, title: why.count <= 48 ? why : "Не выполнено", detail: why)
        case .succeeded:
            break
        }

        let reply = (facts.reply ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let unchecked = facts.results.contains { !$0.confirmed || ($0.keyEvents && !$0.observed) }
            || facts.planned.contains(where: unobservedInput.contains)
        if unchecked {
            let what = summaries.joined(separator: "\n")
            let single = summaries.count == 1 ? summaries[0] : ""
            return ResultPresentation(
                kind: .unverified,
                title: !single.isEmpty && single.count <= 30 ? "Не проверено: " + lowercasedFirst(single) : "Результат не проверен",
                detail: [reply, what, "Проверьте на экране."].filter { !$0.isEmpty }.joined(separator: "\n"))
        }
        if effects.isEmpty {
            let text = reply.isEmpty ? (summaries.last ?? tidy(summaryText)) : reply
            if text.isEmpty { return ResultPresentation(kind: .done, title: "Готово") }
            let line = text.components(separatedBy: .newlines)[0]
            return ResultPresentation(kind: .answer, title: line.count <= 48 && line == text ? line : "Ответ готов", detail: text)
        }
        if effects.allSatisfy(drafts.contains) {
            return ResultPresentation(kind: .draft, title: "Черновик готов",
                                      detail: (["Ничего не отправлено."] + summaries).joined(separator: "\n"))
        }
        let single = summaries.count == 1 ? summaries[0] : ""
        let detail = [reply, summaries.joined(separator: "\n")].filter { !$0.isEmpty }.joined(separator: "\n")
        return ResultPresentation(kind: .done, title: !single.isEmpty && single.count <= 48 ? single : "Готово",
                                  detail: detail.isEmpty || detail == single ? nil : detail)
    }

    /// Timings and element numbers belong to the journal, not to the person.
    static func tidy(_ text: String) -> String {
        text.replacing(/\s*\(\d+([.,]\d+)?\s*(ms|мс)\)/, with: "")
            .replacing(/@\d+\s*/, with: "")
            .replacing(/\s{2,}/, with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func lowercasedFirst(_ text: String) -> String {
        guard let first = text.first, text.dropFirst().first?.isUppercase != true else { return text }
        return first.lowercased() + text.dropFirst()
    }
}

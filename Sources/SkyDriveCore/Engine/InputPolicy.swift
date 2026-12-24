import Foundation

/// An ephemeral, local comparison with the focused control. No field value or AX
/// handle enters a trace, persisted plan, provider request or global paste cache.
struct InputTarget: Sendable {
    let window: String
    let label: String
    let role: String
    let secure: Bool
    var contentReadable = true
    let current: @Sendable () -> Bool

    /// A short-lived, local change detector. String.hashValue treats canonically
    /// equivalent spellings as equal. A reviewed payload is bound to its bytes.
    static func valueStamp(_ text: String?) -> Int? {
        guard let text, text.utf8.count <= 256_000 else { return nil }
        return Array(text.utf8).hashValue
    }

    func validate() throws {
        try Task.checkCancellation()
        guard !secure, current() else { throw EngineError.refused(ObservedWindow.changed) }
    }
}

protocol InputTargetProviding: WindowSnapshotEngine {
    func inputTarget() throws -> InputTarget
}

enum InputPolicy {
    static let manual = "Для отправки в Telegram назови адресата и точный текст. Можно отправить вручную."
    static let human = "Покупки, платежи и ввод секретных данных оставляю тебе."

    static func bindsFocus(_ op: OpCall) -> Bool {
        ["keys.type", "keys.press", "text.paste", "menu.click"].contains(op.name)
    }

    static func isSubmission(_ op: OpCall) -> Bool {
        switch op.name {
        case "keys.press":
            let combo = RiskTable.normalizeCombo(op["combo"] ?? "")
            return combo.split(separator: "+").last == "return" || combo == "shift+cmd+d"
        case "text.paste": return op["submit"] == "1"
        default: return false
        }
    }

    /// Ask for this particular field when it is in front, after any earlier
    /// navigation. A blanket approval of a plan cannot name that field.
    static func needsFocusedReview(_ action: StepAction) -> Bool {
        guard case .op(let op) = action else { return false }
        if isSubmission(op) || (op.name == "menu.click" && RiskTable.classify(op) == .requiresConfirmation) { return true }
        return op.name == "keys.press" && RiskTable.deletes(op["combo"] ?? "")
    }

    static func rawSend(_ label: String) -> Bool {
        !Set(RiskTable.words(label)).isDisjoint(with: ["send", "submit", "отправить", "отправь", "отправьте"])
    }

    static func refusal(_ op: OpCall, bundle: String?, target: InputTarget?) -> String? {
        if ["keys.type", "text.paste", "msg.send", "msg.compose", "mail.compose", "clip.set"].contains(op.name),
           let text = op["text"] ?? op["body"], let reason = TypedTextGuard.payloadRefusal(for: text) { return reason }
        guard bindsFocus(op) else { return nil }
        if target?.secure == true { return human }
        let window = target?.window ?? ""
        let label = target?.label ?? ""
        let menu = op.name == "menu.click" ? op["item"] ?? "" : ""
        let space = op.name == "keys.press" && RiskTable.normalizeCombo(op["combo"] ?? "") == "space"
        let submit = isSubmission(op)
        if submit && target?.contentReadable == false {
            return "Не удалось проверить содержимое поля. Отправь вручную."
        }
        let telegram = TelegramIntent.handles(bundle) || TelegramIntent.handles(op["app"])
        if telegram && (submit || rawSend(menu) || (space && rawSend(label))) { return manual }
        if ["keys.type", "text.paste"].contains(op.name), let text = op["text"] {
            if text.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) && $0 != "\n" }) {
                return "Убери управляющие символы из текста."
            }
            if text.contains(where: \.isNewline) {
                let terminal = ["com.apple.terminal", "com.googlecode.iterm2", "com.mitchellh.ghostty", "dev.warp.warp-stable"]
                if telegram || [bundle, op["app"]].compactMap({ $0?.lowercased() }).contains(where: terminal.contains) {
                    return "Вставь многострочный текст вручную."
                }
            }
        }
        if RiskTable.humanOnly(label: menu, role: "AXMenuItem", context: window) { return human }
        if submit || space {
            if RiskTable.humanOnly(label: label, role: "AXButton", context: window) ||
                RiskTable.humanOnly(label: "Подтвердить", role: "AXButton", context: window + " " + label) { return human }
        }
        return nil
    }

    static func review(_ op: OpCall, app: FrontApp?, target: InputTarget?) -> ConfirmationRequest? {
        let place = [app?.name, target?.window].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " — ")
        if isSubmission(op) {
            let action = op.name == "text.paste" ? "Вставить текст и нажать Return" : "Нажать \(op["combo"] ?? "Return")"
            return ConfirmationRequest(action: action, recipient: place, detail: op["text"] ?? target?.label)
        }
        if op.name == "keys.press" {
            if RiskTable.deletes(op["combo"] ?? "") {
                return ConfirmationRequest(action: "Удалить с помощью \(op["combo"] ?? "Delete")", recipient: place, detail: target?.label)
            }
            if RiskTable.normalizeCombo(op["combo"] ?? "") == "space", let target {
                // Space activates focused web controls even when the page
                // presents them as a tab, a radio item or a heading.
                guard var card = RiskTable.clickRequest(label: target.label) else { return nil }
                card.recipient = place
                return card
            }
        }
        if op.name == "menu.click", let label = op["item"] { return RiskTable.clickRequest(label: label, axRole: "AXMenuItem") }
        return nil
    }
}

/// Compares the full field including the middle and surrounding text. The expected
/// value is scoped to one operation and never gets serialized.
struct InsertionEvidence: Sendable {
    private let expected: String

    init?(before: String, selection: NSRange?, text: String) {
        guard !text.isEmpty, before.utf8.count <= 256_000 else { return nil }
        if before.isEmpty { expected = text; return }
        // Foundation on Darwin can accept an NSRange splitting a surrogate pair.
        // Require both AX UTF-16 offsets to be actual Character boundaries.
        guard let selection, selection.location >= 0, selection.location <= before.utf16.count,
              selection.length >= 0, selection.length <= before.utf16.count - selection.location,
              let start = String.Index(utf16Offset: selection.location, in: before).samePosition(in: before),
              let end = String.Index(utf16Offset: NSMaxRange(selection), in: before).samePosition(in: before)
        else { return nil }
        expected = before.replacingCharacters(in: start..<end, with: text)
    }

    func matches(_ value: String?) -> Bool { value?.utf8.elementsEqual(expected.utf8) == true }
    static func canSubmit(value: String?, text: String) -> Bool {
        !text.isEmpty && value?.utf8.elementsEqual(text.utf8) == true
    }
}

/// Compare the actual selection and pasteboard, without retaining either after this step.
enum SelectionEvidence {
    static func copied(_ selected: String?, before: Int, after: Int, value: String?) -> Bool {
        guard before != after, let selected, !selected.isEmpty, let value else { return false }
        return value.utf8.elementsEqual(selected.utf8)
    }

    static func all(_ text: String?, range: NSRange?) -> Bool {
        guard let text, !text.isEmpty else { return false }
        return range == NSRange(location: 0, length: text.utf16.count)
    }
}

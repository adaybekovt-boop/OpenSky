import Foundation

/// A native sender resolves a display name before asking and once more before
/// dispatch. Only an explicit handle or a single full name may identify a person.
protocol MessageAddressResolving: OperationHandler {
    func address(for recipient: String, context: ExecContext) async throws -> String?
}

enum MessageAddress {
    static let manual = "Не удалось однозначно проверить получателя в Сообщениях. Выбери контакт вручную."

    static func explicit(_ raw: String) -> String? {
        guard !raw.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) else { return nil }
        let value = raw.trimmingCharacters(in: .whitespaces)
        if value.wholeMatch(of: /[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\.[A-Za-z]{2,}/) != nil { return value }
        let digits = value.filter(\.isNumber)
        guard (7...15).contains(digits.count), value.wholeMatch(of: /\+?[0-9() -]+/) != nil else { return nil }
        return (value.first == "+" ? "+" : "") + digits
    }

    static func unique(_ recipient: String, among records: String) -> String? {
        let wanted = TelegramIntent(recipient: recipient, text: "", send: false, app: nil)
        let rows = records.split(separator: "\n")
        guard !rows.isEmpty, rows.count <= 500 else { return nil }
        var possible: [(String, String)] = []
        for row in rows {
            let parts = row.split(separator: "\t", omittingEmptySubsequences: false)
            guard parts.count == 2 else { return nil }
            let name = String(parts[0]).trimmingCharacters(in: .whitespaces)
            guard let first = name.split(whereSeparator: \.isWhitespace).first else { continue }
            if wanted.matches(String(first)) || wanted.matches(name) { possible.append((name, String(parts[1]))) }
        }
        guard possible.count == 1, let only = possible.first, wanted.matches(only.0) else { return nil }
        return explicit(only.1)
    }

    static func requested(_ raw: String) -> Bool {
        let command = EverydaySpeech.clean(raw)
        guard !EverydaySpeech.explanationOnly(raw), !EverydaySpeech.nonAction(command) else { return false }
        let words = Utterance(raw).words.filter { !$0.quoted && !SimpleCommand.fillers.contains($0.token.norm) }
        guard let verb = words.first?.token.norm else { return false }
        return ["отправь", "отправить", "пошли", "шли", "ответь", "сообщи", "передай", "send", "reply"].contains(verb)
            && !words.contains(where: { ["telegram", "телеграм", "телеграме"].contains($0.token.norm) })
    }
}

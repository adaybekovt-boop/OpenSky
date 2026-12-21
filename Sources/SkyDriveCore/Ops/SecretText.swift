import Foundation

/// Text that is about a secret and not worth typing for the person: card data and pins always, passwords only when a value
/// seems to be written next to the word («мой пароль qwerty123», «password: hunter2»), not in an ordinary sentence («забыл пароль от почты»).
public enum SecretText {
    static let always = ["passcode", "пин-код", "пин код", "пинкод", "cvv", "cvc", "номер карты", "номер карту", "номера карты", "card number",
                         "секретный ключ", "api key", "api-ключ"]
    static let wordsForPassword = ["парол", "password"]

    public static func mentionsSecret(_ text: String) -> Bool {
        let l = text.lowercased()
        if always.contains(where: { l.contains($0) }) { return true }
        guard wordsForPassword.contains(where: { l.contains($0) }) else { return false }
        return hasValueNearby(l)
    }

    /// «пароль: x», «пароль это x», «password = x» or a word that looks like a password anywhere in the text.
    static func hasValueNearby(_ lower: String) -> Bool {
        if let re = try? NSRegularExpression(pattern: #"(парол\w*|password)\s*(:|=|—|–|-|это|is)\s*\S{3,}"#) {
            if re.firstMatch(in: lower, range: NSRange(lower.startIndex..., in: lower)) != nil { return true }
        }
        for raw in lower.split(whereSeparator: { $0.isWhitespace || ",;()«»\"".contains($0) }) {
            let token = raw.trimmingCharacters(in: CharacterSet(charactersIn: ".!?:"))
            guard token.count >= 6 else { continue }
            let hasDigit = token.contains(where: \.isNumber)
            let hasLetter = token.contains(where: \.isLetter)
            let hasSymbol = token.contains { "!@#$%^&*_+=".contains($0) }
            if (hasDigit && hasLetter) || (hasSymbol && hasLetter) { return true }
        }
        return false
    }
}

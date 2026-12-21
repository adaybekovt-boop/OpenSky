import Foundation

// MARK: - secrets never reach logs

public enum Secrets {
    /// Key-shaped tokens of every service SkyDrive talks to, a bearer header and a JWT.
    nonisolated(unsafe) private static let keyExpressions: [NSRegularExpression] = [
        "sk-ant-[A-Za-z0-9_\\-]{8,}",               // Anthropic
        "sk-[A-Za-z0-9_\\-]{16,}",                  // OpenAI (sk-…, sk-proj-…)
        "gsk_[A-Za-z0-9]{20,}",                     // Groq
        "nvapi-[A-Za-z0-9_\\-]{20,}",               // NVIDIA
        "xai-[A-Za-z0-9_\\-]{20,}",                 // xAI
        "AIza[0-9A-Za-z_\\-]{30,}",                 // Google
        "Bearer\\s+[A-Za-z0-9._\\-]{12,}",
        "eyJ[A-Za-z0-9_\\-]{8,}\\.[A-Za-z0-9_\\-]{8,}\\.[A-Za-z0-9_\\-]{8,}",   // JWT
    ].compactMap { try? NSRegularExpression(pattern: $0) }

    /// «код: 482913», «password 12345678»: the digits go, the word stays.
    nonisolated(unsafe) private static let codeExpression = try? NSRegularExpression(
        pattern: "(код|code|otp|пароль|password|pin|cvv|cvc)(\\s*[:=]?\\s*)(\\d{4,8})\\b", options: [.caseInsensitive])

    /// 13–19 digits, in groups or not: replaced only when the Luhn check passes, so order numbers stay readable.
    nonisolated(unsafe) private static let cardExpression = try? NSRegularExpression(pattern: "(?<![\\d])(?:\\d[ \\-]?){12,18}\\d(?![\\d])")

    /// Replaces every known secret and every key-shaped token in `text`.
    public static func redact(_ text: String, secrets: [String] = []) -> String {
        var out = text
        for s in secrets where s.count >= 8 { out = out.replacingOccurrences(of: s, with: "«ключ»") }
        for re in keyExpressions {
            out = re.stringByReplacingMatches(in: out, range: NSRange(out.startIndex..., in: out), withTemplate: "«ключ»")
        }
        if let re = codeExpression {
            out = re.stringByReplacingMatches(in: out, range: NSRange(out.startIndex..., in: out), withTemplate: "$1$2«код»")
        }
        if let re = cardExpression {
            let ns = out as NSString
            let matches = re.matches(in: out, range: NSRange(location: 0, length: ns.length))
            for m in matches.reversed() {
                let digits = ns.substring(with: m.range).filter(\.isNumber)
                if (13...19).contains(digits.count), luhnValid(digits) {
                    out = (out as NSString).replacingCharacters(in: m.range, with: "«карта»")
                }
            }
        }
        return out
    }

    /// The Luhn checksum of a card number given as digits only.
    public static func luhnValid(_ digits: String) -> Bool {
        var sum = 0
        var double = false
        for ch in digits.reversed() {
            guard let d = ch.wholeNumberValue else { return false }
            var v = d
            if double { v *= 2; if v > 9 { v -= 9 } }
            sum += v
            double.toggle()
        }
        return digits.count >= 13 && sum % 10 == 0
    }
}

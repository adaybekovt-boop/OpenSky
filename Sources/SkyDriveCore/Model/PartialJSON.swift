import Foundation

/// Reads one string value out of a JSON object that has not finished arriving: `{"text":"Привет, как`
/// gives «Привет, как». That is how the answer shows on the card while the model is still writing it.
public enum PartialJSON {
    /// The decoded text of the top-level key `key` as far as it has arrived; nil while the key or its string is not there yet.
    /// An escape that is cut in the middle («\u04») waits for the rest.
    public static func stringValue(forKey key: String, in text: String) -> String? {
        let chars = Array(text.unicodeScalars)
        var i = 0
        func skipSpace() { while i < chars.count, " \n\r\t".unicodeScalars.contains(chars[i]) { i += 1 } }
        skipSpace()
        guard i < chars.count, chars[i] == "{" else { return nil }
        i += 1
        while i < chars.count {
            skipSpace()
            guard i < chars.count else { return nil }
            if chars[i] == "}" { return nil }
            if chars[i] == "," { i += 1; continue }
            // a key
            guard chars[i] == "\"" else { return nil }
            guard let (name, afterKey, keyDone) = readString(chars, from: i + 1), keyDone else { return nil }
            i = afterKey
            skipSpace()
            guard i < chars.count, chars[i] == ":" else { return nil }
            i += 1
            skipSpace()
            guard i < chars.count else { return nil }
            if name == key {
                guard chars[i] == "\"", let (value, _, _) = readString(chars, from: i + 1) else { return nil }
                return value
            }
            // another key: its value is passed over
            guard let next = skipValue(chars, from: i) else { return nil }
            i = next
        }
        return nil
    }

    /// What is new in `text` after the `sent` scalars already passed on (scalars, so a combining mark that arrives later is safe).
    public static func newPart(of text: String, afterScalars sent: Int) -> (part: String, total: Int) {
        let scalars = text.unicodeScalars
        let total = scalars.count
        guard total > sent else { return ("", sent) }
        return (String(String.UnicodeScalarView(scalars.dropFirst(sent))), total)
    }

    /// Reads a string body (after the opening quote). Returns the text so far, the index after what was read, and whether the closing quote was seen.
    private static func readString(_ c: [Unicode.Scalar], from start: Int) -> (String, Int, Bool)? {
        var out = String.UnicodeScalarView()
        var i = start
        while i < c.count {
            let ch = c[i]
            if ch == "\"" { return (String(out), i + 1, true) }
            if ch != "\\" { out.append(ch); i += 1; continue }
            guard i + 1 < c.count else { return (String(out), i, false) }          // a lone backslash at the end waits
            let e = c[i + 1]
            switch e {
            case "n": out.append("\n"); i += 2
            case "t": out.append("\t"); i += 2
            case "r": out.append("\r"); i += 2
            case "b": out.append("\u{8}"); i += 2
            case "f": out.append("\u{c}"); i += 2
            case "\"", "\\", "/": out.append(e); i += 2
            case "u":
                guard i + 5 < c.count, let high = hex(c[i + 2...i + 5]) else { return (String(out), i, false) }
                if (0xD800...0xDBFF).contains(high) {
                    // a pair: the low half must have arrived too
                    guard i + 11 < c.count, c[i + 6] == "\\", c[i + 7] == "u", let low = hex(c[i + 8...i + 11]), (0xDC00...0xDFFF).contains(low) else {
                        return (String(out), i, false)
                    }
                    let scalar = 0x10000 + ((high - 0xD800) << 10) + (low - 0xDC00)
                    if let u = Unicode.Scalar(scalar) { out.append(u) }
                    i += 12
                } else {
                    if let u = Unicode.Scalar(high) { out.append(u) }
                    i += 6
                }
            default: i += 2                                                         // an unknown escape is dropped
            }
        }
        return (String(out), i, false)
    }

    private static func hex(_ s: ArraySlice<Unicode.Scalar>) -> UInt32? {
        var v: UInt32 = 0
        for ch in s {
            guard let d = Character(ch).hexDigitValue else { return nil }
            v = v * 16 + UInt32(d)
        }
        return v
    }

    /// The index after a whole value (string, number, literal, object, array), nil while it is still arriving.
    private static func skipValue(_ c: [Unicode.Scalar], from start: Int) -> Int? {
        var i = start
        var depth = 0
        var inString = false
        var escaped = false
        while i < c.count {
            let ch = c[i]
            if inString {
                if escaped { escaped = false } else if ch == "\\" { escaped = true } else if ch == "\"" { inString = false; if depth == 0 { return i + 1 } }
            } else {
                switch ch {
                case "\"": inString = true
                case "{", "[": depth += 1
                case "}", "]":
                    if depth == 0 { return i }
                    depth -= 1
                    if depth == 0 { return i + 1 }
                case ",": if depth == 0 { return i }
                default: break
                }
            }
            i += 1
        }
        return nil
    }
}

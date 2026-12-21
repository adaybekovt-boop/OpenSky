import Foundation

/// Safe arithmetic evaluator for spoken/typed expressions ("15 процентов от 2300", "пять плюс семь", "2^10", "корень из 144").
public enum MathEval {
    public static func evaluate(_ text: String, requireOperator: Bool = true) -> Double? {
        var s = text.lowercased().replacingOccurrences(of: "ё", with: "е")
        s = s.replacingOccurrences(of: "×", with: "*").replacingOccurrences(of: "÷", with: "/")
        s = regexReplace(s, #"(\d),(\d)"#, "$1.$2")
        // "A процентов от B" → (A*B/100)
        s = regexReplace(s, #"(\d+(?:\.\d+)?)\s*(?:процентов|процента|процент|%)\s*от\s*(\d+(?:\.\d+)?)"#, "($1*$2/100)")
        let phrases: [(String, String)] = [
            (#"умножить\s+на|умножь\s+на|помножить\s+на|умноженное\s+на|\bиксов\b|\bна\s+умножить\b|\bx\b|\bх\b"#, " * "),
            (#"разделить\s+на|подели\s+на|поделить\s+на|делить\s+на|деленное\s+на|разделенное\s+на"#, " / "),
            (#"в\s+степени|возвести\s+в|\bpow\b"#, " ^ "),
            (#"\btimes\b|\bmultiplied\s+by\b"#, " * "),
            (#"\bdivided\s+by\b|\bover\b"#, " / "),
            (#"в\s+квадрате"#, " ^ 2 "),
            (#"в\s+кубе"#, " ^ 3 "),
            (#"\bплюс\b|\bplus\b"#, " + "),
            (#"\bминус\b|\bminus\b|\bwithout\b"#, " - "),
            (#"\bumножить\b"#, " * "),
            (#"квадратный\s+корень\s+из|корень\s+квадратный\s+из|корень\s+из|\bsqrt\b|\bкорень\b"#, " sqrt "),
            (#"\bскобка\s+открывается\b|\bоткрыть\s+скобку\b"#, " ( "),
            (#"\bскобка\s+закрывается\b|\bзакрыть\s+скобку\b"#, " ) "),
        ]
        for (p, r) in phrases { s = regexReplace(s, p, r) }
        // «7 на 8»: a lone «на» between numbers is a product.
        if !s.contains(where: { "+-*/^".contains($0) }) { s = regexReplace(s, #"(?<=\S)\s+на\s+(?=\S)"#, " * ") }
        s = regexReplace(s, #"([\+\-\*/\^\(\)%:])"#, " $1 ")
        s = s.replacingOccurrences(of: " : ", with: " / ")
        // The tokenizer trims brackets off the edges of a word as sentence punctuation, so a lone «(» would vanish and
        // «(2+3)*4» would be read as «2+3*4». Brackets travel as private marks instead.
        s = s.replacingOccurrences(of: "(", with: " ⟦ ").replacingOccurrences(of: ")", with: " ⟧ ")

        var tokens: [MathToken] = []
        let words = RuMorph.tokenize(s)
        var i = 0
        while i < words.count {
            let w = words[i].norm
            if let v = Double(w) { tokens.append(.num(v)); i += 1; continue }
            if let (v, used) = NumberWords.parse(words[i...]) { tokens.append(.num(Double(v))); i += used; continue }
            switch w {
            case "+", "-", "*", "/", "^": tokens.append(.op(Character(w))); i += 1
            case "⟦": tokens.append(.lparen); i += 1
            case "⟧": tokens.append(.rparen); i += 1
            case "%": tokens.append(.percent); i += 1
            case "sqrt": tokens.append(.sqrt); i += 1
            case "равно", "будет", "сколько", "сколько будет", "посчитай", "вычисли", "результат", "=", "?": i += 1
            default: return nil
            }
        }
        guard !tokens.isEmpty else { return nil }
        if requireOperator {
            let hasOp = tokens.contains { t in
                switch t { case .op, .sqrt, .percent: return true; default: return false }
            }
            guard hasOp else { return nil }
        }
        var parser = MathParser(tokens: tokens)
        guard let v = parser.parseExpression(), parser.atEnd, v.isFinite else { return nil }
        return v
    }

    public static func format(_ v: Double) -> String {
        if v == v.rounded(), abs(v) < 1e15 { return String(Int64(v)) }
        let s = String(format: "%.6f", v)
        var out = s
        while out.hasSuffix("0") { out.removeLast() }
        if out.hasSuffix(".") { out.removeLast() }
        return out.replacingOccurrences(of: ".", with: ",")
    }

    private static func regexReplace(_ s: String, _ pattern: String, _ template: String) -> String {
        guard let re = try? NSRegularExpression(pattern: pattern, options: []) else { return s }
        return re.stringByReplacingMatches(in: s, options: [], range: NSRange(location: 0, length: (s as NSString).length), withTemplate: template)
    }
}

private enum MathToken {
    case num(Double)
    case op(Character)
    case lparen, rparen, percent, sqrt
}

private struct MathParser {
    let tokens: [MathToken]
    var pos = 0
    init(tokens: [MathToken]) { self.tokens = tokens }
    var atEnd: Bool { pos >= tokens.count }

    mutating func parseExpression() -> Double? {
        guard var lhs = parseTerm() else { return nil }
        while pos < tokens.count, case .op(let o) = tokens[pos], o == "+" || o == "-" {
            pos += 1
            guard let rhs = parseTerm() else { return nil }
            lhs = o == "+" ? lhs + rhs : lhs - rhs
        }
        return lhs
    }

    mutating func parseTerm() -> Double? {
        guard var lhs = parsePower() else { return nil }
        while pos < tokens.count, case .op(let o) = tokens[pos], o == "*" || o == "/" {
            pos += 1
            guard let rhs = parsePower() else { return nil }
            if o == "/" { if rhs == 0 { return nil }; lhs /= rhs } else { lhs *= rhs }
        }
        return lhs
    }

    mutating func parsePower() -> Double? {
        // A leading minus is looser than ^, as in school arithmetic: -2^2 is -(2^2), and 2^-2 is 2 to the power of -2.
        if pos < tokens.count, case .op(let o) = tokens[pos], o == "-" {
            pos += 1
            return parsePower().map { -$0 }
        }
        guard let base = parsePrimary() else { return nil }
        if pos < tokens.count, case .op(let o) = tokens[pos], o == "^" {
            pos += 1
            guard let exp = parsePower() else { return nil }
            return pow(base, exp)
        }
        return base
    }

    mutating func parsePrimary() -> Double? {
        guard pos < tokens.count else { return nil }
        var value: Double
        switch tokens[pos] {
        case .num(let v):
            pos += 1
            value = v
        case .lparen:
            pos += 1
            guard let v = parseExpression(), pos < tokens.count, case .rparen = tokens[pos] else { return nil }
            pos += 1
            value = v
        case .sqrt:
            pos += 1
            let arg: Double?
            if pos < tokens.count, case .lparen = tokens[pos] { arg = parsePrimary() } else { arg = parsePrimary() }
            guard let a = arg, a >= 0 else { return nil }
            value = a.squareRoot()
        default:
            return nil
        }
        while pos < tokens.count, case .percent = tokens[pos] {
            pos += 1
            value /= 100
        }
        return value
    }
}

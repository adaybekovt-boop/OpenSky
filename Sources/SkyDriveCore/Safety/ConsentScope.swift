import Foundation

/// The app a step is aimed at when it acts on «whatever is in front» (keys, paste, a click).
public enum ConsentTarget: Hashable, Sendable {
    /// Not aimed at the front app (volume, a URL, a library op with its own target).
    case none
    /// The app that is in front now, by process.
    case process(Int32)
    /// The app an earlier step of the same plan brings forward.
    case bundle(String)
}

/// The front app as the engine sees it right before a step.
public struct FrontApp: Sendable, Equatable {
    public let pid: Int32
    public let bundleID: String?
    public let name: String
    public init(pid: Int32, bundleID: String?, name: String) {
        self.pid = pid
        self.bundleID = bundleID
        self.name = name
    }
}

/// What one «да» covers: exactly this step, this action, these resolved arguments, aimed at this app.
public struct ConsentToken: Hashable, Sendable {
    public let stepID: String
    public let action: String
    /// Length-prefixed key/value pairs. User text may contain any delimiter.
    public let args: String
    public let target: ConsentTarget

    public init(stepID: String, action: String, args: [String: String], target: ConsentTarget = .none) {
        self.stepID = stepID
        self.action = action
        self.args = Self.canonical(args)
        self.target = target
    }

    static func canonical(_ args: [String: String]) -> String {
        args.keys.sorted().map { part($0) + part(args[$0] ?? "") }.joined()
    }

    private static func part(_ s: String) -> String {
        "\(s.utf8.count):" + s
    }

    /// The part that must match exactly; the target is checked against the front app at run time.
    var key: String { Self.part(stepID) + Self.part(action) + args }

    /// A short, stable fingerprint (FNV-1a 64) for logs and the trace. Never the arguments themselves.
    public var digest: String {
        var t: String
        switch target {
        case .none: t = "-"
        case .process(let p): t = "pid:\(p)"
        case .bundle(let b): t = "bundle:\(b)"
        }
        var h: UInt64 = 0xcbf2_9ce4_8422_2325
        for b in (key + "\u{1E}" + t).utf8 {
            h ^= UInt64(b)
            h = h &* 0x0000_0100_0000_01B3
        }
        let hex = String(h, radix: 16)
        return String(repeating: "0", count: max(0, 16 - hex.count)) + hex
    }

    /// The step may run against `front`: an unbound token always matches; a bound one only its own app.
    func allows(_ front: FrontApp?) -> Bool {
        switch target {
        case .none: return true
        case .process(let pid): return front?.pid == pid
        case .bundle(let id): return front?.bundleID?.lowercased() == id.lowercased()
        }
    }
}

/// Everything the user said «да» to in one question. A step not in it, a step whose arguments changed,
/// or a step that would now act on another app than the one on the card, is asked about again.
public struct ConsentScope: Sendable, Equatable {
    private var tokens: [String: ConsentToken] = [:]

    public static let none = ConsentScope()

    public init() {}

    public init<S: Sequence>(_ tokens: S) where S.Element == ConsentToken {
        for t in tokens { self.tokens[t.key] = t }
    }

    public var isEmpty: Bool { tokens.isEmpty }
    public var count: Int { tokens.count }
    public var digests: [String] { tokens.values.map(\.digest).sorted() }

    public mutating func insert(_ t: ConsentToken) { tokens[t.key] = t }

    public mutating func formUnion(_ other: ConsentScope) {
        for (k, v) in other.tokens { tokens[k] = v }
    }

    /// The same model call id cannot spend an earlier approval twice.
    mutating func consume(stepID: String, action: String, args: [String: String], front: FrontApp?) -> Bool {
        let probe = ConsentToken(stepID: stepID, action: action, args: args)
        guard let token = tokens.removeValue(forKey: probe.key) else { return false }
        return token.allows(front)
    }

    /// True when exactly this step with exactly these arguments was approved, for the app in front now.
    public func covers(stepID: String, action: String, args: [String: String], front: FrontApp?) -> Bool {
        let probe = ConsentToken(stepID: stepID, action: action, args: args)
        guard let t = tokens[probe.key] else { return false }
        return t.allows(front)
    }
}

/// One line of the confirmation card: what will happen and to what.
public struct ConsentItem: Sendable, Equatable {
    public let stepID: String
    public let description: String
    /// Who or what it is aimed at, in words («Telegram», «example.com»), when known.
    public let target: String?

    public init(stepID: String, description: String, target: String? = nil) {
        self.stepID = stepID
        self.description = description
        self.target = target
    }

    public var line: String {
        guard let target, !target.isEmpty, !description.contains(target) else { return description }
        return "\(description) → \(target)"
    }
}

public enum RussianPlural {
    /// 1 действие, 2 действия, 5 действий, 21 действие, 11 действий.
    public static func form(_ n: Int, _ one: String, _ few: String, _ many: String) -> String {
        let n10 = abs(n) % 10, n100 = abs(n) % 100
        if n10 == 1 && n100 != 11 { return one }
        if (2...4).contains(n10) && !(12...14).contains(n100) { return few }
        return many
    }
}

/// Builds the card text for every risky step of a plan at once.
public enum ConsentCard {
    /// One risky step: its own words. Several: a header with the count and every step, numbered, with its target.
    public static func text(for items: [ConsentItem], fallback: String) -> (action: String, recipient: String?, items: [String]) {
        guard !items.isEmpty else { return (fallback, nil, []) }
        if items.count == 1 {
            let only = items[0]
            return (only.description, only.target.flatMap { only.description.contains($0) ? nil : $0 }, [])
        }
        let header = "Подтвердите \(items.count) \(RussianPlural.form(items.count, "действие", "действия", "действий"))"
        let lines = items.enumerated().map { i, item in "\(i + 1). \(item.line)" }
        return (header, nil, lines)
    }
}

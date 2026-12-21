import Foundation

/// «0.0.1-alpha», «v0.2.0-beta.3», «1.0.0». Ordered like SemVer: a pre-release comes before its release,
/// numeric parts of the pre-release compare as numbers («alpha.10» after «alpha.2»).
public struct AppVersion: Comparable, Sendable, CustomStringConvertible {
    public let major: Int
    public let minor: Int
    public let patch: Int
    public let pre: [String]

    public init?(_ text: String) {
        var s = text.trimmingCharacters(in: .whitespaces)
        if s.hasPrefix("v") || s.hasPrefix("V") { s.removeFirst() }
        let main = s.split(separator: "+", maxSplits: 1).first.map(String.init) ?? s
        let parts = main.split(separator: "-", maxSplits: 1).map(String.init)
        guard let head = parts.first else { return nil }       // an empty text has no version
        let nums = head.split(separator: ".").map { Int($0) }
        guard (1...3).contains(nums.count), nums.allSatisfy({ $0 != nil }) else { return nil }
        major = nums[0] ?? 0
        minor = nums.count > 1 ? (nums[1] ?? 0) : 0
        patch = nums.count > 2 ? (nums[2] ?? 0) : 0
        pre = parts.count > 1 ? parts[1].split(separator: ".").map(String.init) : []
    }

    public var isPrerelease: Bool { !pre.isEmpty }

    public var description: String {
        "\(major).\(minor).\(patch)" + (pre.isEmpty ? "" : "-" + pre.joined(separator: "."))
    }

    public static func < (a: AppVersion, b: AppVersion) -> Bool {
        if (a.major, a.minor, a.patch) != (b.major, b.minor, b.patch) {
            return (a.major, a.minor, a.patch) < (b.major, b.minor, b.patch)
        }
        if a.pre.isEmpty || b.pre.isEmpty { return !a.pre.isEmpty && b.pre.isEmpty }
        for (x, y) in zip(a.pre, b.pre) where x != y {
            switch (Int(x), Int(y)) {
            case let (i?, j?): return i < j
            case (.some, nil): return true
            case (nil, .some): return false
            default: return x < y
            }
        }
        return a.pre.count < b.pre.count
    }

    public static func == (a: AppVersion, b: AppVersion) -> Bool {
        (a.major, a.minor, a.patch) == (b.major, b.minor, b.patch) && a.pre == b.pre
    }

    /// The running app's version: SKYNTVersion (with the pre-release tag) or CFBundleShortVersionString.
    public static var current: AppVersion? {
        let info = Bundle.main.infoDictionary ?? [:]
        let text = info["SKYNTVersion"] as? String ?? info["CFBundleShortVersionString"] as? String ?? ""
        return AppVersion(text)
    }
}

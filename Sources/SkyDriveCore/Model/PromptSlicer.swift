import Foundation

/// For providers with per-minute token limits or no prompt cache (Groq, NVIDIA, local servers): instead of the whole
/// library and app list, the request carries the commands and apps that fit this phrase. Pure and cheap (< 1 ms).
public enum PromptSlicer {
    public struct Command: Sendable, Equatable {
        public let id: String
        public let title: String
        public let phrases: [String]
        public let priority: Int
        public init(id: String, title: String, phrases: [String], priority: Int = 0) {
            self.id = id
            self.title = title
            self.phrases = phrases
            self.priority = priority
        }
    }

    public struct App: Sendable, Equatable {
        public let bundleID: String
        public let names: [String]
        public init(bundleID: String, names: [String]) {
            self.bundleID = bundleID
            self.names = names
        }
    }

    /// Commands that are useful for almost any phrase, used to fill the slice when little matches.
    public static let staples = ["app.open", "app.quit", "vol.set", "media.control", "web.search", "br.tab.new", "clip.read", "fs.open_named"]

    /// Words of 2+ letters, lowercased, ё → е.
    public static func words(_ s: String) -> [String] {
        let lowered = s.lowercased().replacingOccurrences(of: "ё", with: "е")
        return String(lowered.map { $0.isLetter || $0.isNumber ? $0 : " " })
            .split(separator: " ").map(String.init).filter { $0.count >= 2 }
    }

    /// A rough stem: Russian endings vary («громче», «громкость», «громко»), so long words keep their first letters.
    public static func stem(_ w: String) -> String {
        w.count >= 6 ? String(w.prefix(w.count >= 8 ? 5 : 4)) : w
    }

    static let stopWords: Set<String> = ["мне", "пожалуйста", "ну", "давай", "это", "эту", "этот", "the", "please", "and", "или", "на", "по", "до", "из", "за", "для"]

    static func queryStems(_ text: String) -> Set<String> {
        Set(words(text).filter { !stopWords.contains($0) }.map(stem))
    }

    /// Top `k` command ids for the phrase: title and phrase words that share a stem with the user's words.
    /// Ties keep the higher priority, then the id order, so the same phrase always gets the same slice.
    public static func topCommands(for text: String, in commands: [Command], k: Int = 15) -> [String] {
        CommandIndex(commands).top(for: text, k: k)
    }

    /// Index once per library, so each turn only touches the stems in the new request.
    struct CommandIndex: Sendable {
        private let priorities: [String:Int]
        private let postings: [String:[String:Int]]

        init(_ commands: [Command]) {
            var weights: [String:[String:Int]] = [:]
            var priorities: [String:Int] = [:]
            for c in commands {
                priorities[c.id] = c.priority
                for w in Set(words(c.title).map(stem)) { weights[w, default: [:]][c.id, default: 0] += 4 }
                for w in Set(c.phrases.flatMap(words).map(stem)) { weights[w, default: [:]][c.id, default: 0] += 3 }
                for w in Set(c.id.split(separator: ".").map({ stem(String($0)) })) { weights[w, default: [:]][c.id, default: 0] += 2 }
            }
            self.postings = weights
            self.priorities = priorities
        }

        func top(for text: String, k: Int) -> [String] {
            guard k > 0 else { return [] }
            var scores: [String:Int] = [:]
            for word in queryStems(text) {
                guard let hits = postings[word] else { continue }
                for (id, weight) in hits { scores[id, default: 0] += weight }
            }
            let sorted = scores.keys.sorted { a, b in
                if scores[a] != scores[b] { return scores[a, default: 0] > scores[b, default: 0] }
                if priorities[a] != priorities[b] { return priorities[a, default: 0] > priorities[b, default: 0] }
                return a < b
            }
            var out = Array(sorted.prefix(k))
            for id in staples where out.count < k && priorities[id] != nil && !out.contains(id) { out.append(id) }
            return out
        }
    }

    /// Top `k` apps for the phrase; the front app always comes first.
    public static func topApps(for text: String, in apps: [App], front: String?, k: Int = 12) -> [String] {
        let q = queryStems(text)
        var out: [String] = []
        if let front, apps.contains(where: { $0.bundleID == front }) { out.append(front) }
        var scored: [(id: String, score: Int)] = []
        for a in apps where a.bundleID != front {
            let stems = Set(a.names.flatMap(words).map(stem))
            let hits = q.intersection(stems).count
            if hits > 0 { scored.append((a.bundleID, hits)) }
        }
        scored.sort { $0.score != $1.score ? $0.score > $1.score : $0.id < $1.id }
        out += scored.prefix(max(0, k - out.count)).map(\.id)
        return out
    }
}

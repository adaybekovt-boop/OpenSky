import Foundation

// Two commands in one breath: «сделай экран потемнее и звук потише», «открой почту, потом календарь».
// The phrase is cut at «и / а / потом / затем / then / and» or at a comma; every part must be a confident library match by itself.

extension CommandLibrary {
    static let clauseJoiners: Set<String> = ["и", "а", "потом", "затем", "then", "and"]
    static let leadingJoiners: Set<String> = ["и", "а", "потом", "затем", "then", "and", "ещё", "еще", "дальше", "далее", "also"]
    static let partScore = 0.9
    /// A comma before these opens a subordinate clause of the same request («видос, который я могу посмотреть»), never a new command.
    static let subordinators: Set<String> = [
        "который", "которая", "которое", "которые", "которого", "которой", "которую", "котором", "которым", "которых", "которыми",
        "чтобы", "что", "чем", "где", "куда", "откуда", "когда", "если", "пока", "потому", "так", "как", "ибо", "хотя",
        "which", "that", "who", "where", "when", "if", "because", "so",
    ]

    /// True when the open free-text slot of a command swallowed a joiner («найди файл договор и открой заметки»).
    static func eatsClause(_ m: LibraryMatch) -> Bool {
        for (name, b) in m.bindings {
            guard let t = m.command.slots?[name]?.type, t == "text" || t == "query" else { continue }
            let words = RuMorph.tokenize(b.raw).map(\.norm)
            if words.contains(where: { clauseJoiners.contains($0) }) || b.raw.contains(",") { return true }
        }
        return false
    }

    /// Parts of a compound phrase, in order, or nil when the phrase is not one (or a part is not understood).
    public func matchSequence(_ text: String, catalog: AppCatalog, depth: Int = 0) -> [LibraryMatch]? {
        let u = Utterance(text)
        let words = u.words
        guard depth < 2, words.count >= 3, words.count <= 30 else { return nil }
        let ns = text as NSString

        var cuts: [(left: Int, right: Int)] = []   // left = words[0..<left], right = words[right...]
        for i in 1..<words.count - 1 {
            let n = words[i].token.norm
            let prev = words[i - 1].token.norm
            if words[i].quoted { continue } // a conjunction/comma inside a title is data, not another command
            if Self.clauseJoiners.contains(n) {
                if Self.leadingJoiners.contains(prev) { continue }   // «а потом»: cut once, at «а»
                var r = i + 1
                while r < words.count - 1, !words[r].quoted, Self.leadingJoiners.contains(words[r].token.norm) { r += 1 }
                cuts.append((i, r))
            } else {
                let between = ns.substring(with: NSRange(location: words[i - 1].end, length: words[i].start - words[i - 1].end))
                if between.contains(","), !Self.subordinators.contains(n) { cuts.append((i, i)) }
            }
        }
        guard !cuts.isEmpty else { return nil }

        var best: (parts: [LibraryMatch], floor: Double, total: Double)?
        for cut in cuts.prefix(10) {
            guard cut.right < words.count else { continue }
            let leftText = u.rawSpan(0, cut.left)
            let rightText = u.rawSpan(cut.right, words.count)
            guard let left = match(leftText, catalog: catalog), left.score >= Self.partScore, !Self.eatsClause(left) else { continue }
            var rightParts: [LibraryMatch]?
            if let r = match(rightText, catalog: catalog), r.score >= Self.partScore, !Self.eatsClause(r) { rightParts = [r] }
            else if let more = matchSequence(rightText, catalog: catalog, depth: depth + 1) { rightParts = more }
            else if let r = match(u.rawSpan(0, 1) + " " + rightText, catalog: catalog), r.score >= Self.partScore, !Self.eatsClause(r) {
                // «сделай звук потише и экран потемнее»: the second part borrows the first one's verb.
                rightParts = [r]
            }
            guard let rp = rightParts else { continue }
            let parts = [left] + rp
            let floor = parts.map(\.score).min() ?? 0
            let total = parts.map(\.score).reduce(0, +)
            if best.map({ floor > $0.floor + 0.001 || (abs(floor - $0.floor) <= 0.001 && total > $0.total) }) ?? true {
                best = (parts, floor, total)
            }
        }
        return best.map { searchOnOpenedSite($0.parts, catalog: catalog) }
    }

    /// «открой YouTube и найди лофи»: the search belongs to the site just opened, not to Google.
    /// Opening the home page first is then pointless, so the pair becomes one site search.
    func searchOnOpenedSite(_ parts: [LibraryMatch], catalog: AppCatalog) -> [LibraryMatch] {
        var out: [LibraryMatch] = []
        for part in parts {
            if part.command.id == "web.search_any", let prev = out.last, ["web.open_site", "br.tab.new_site"].contains(prev.command.id),
               let site = prev.bindings["site"]?.raw, let query = part.bindings["query"]?.raw,
               let onSite = match("найди на \(site) \(query)", catalog: catalog),
               onSite.command.id == "web.search_site", onSite.score >= Self.partScore {
                if prev.command.id == "br.tab.new_site",
                   case .openURL(let url, _) = plan(for: onSite, inputText: "", catalog: catalog).steps.first?.action {
                    var bindings = prev.bindings
                    bindings["site"]?.extras["home"] = url.absoluteString
                    out[out.count - 1] = LibraryMatch(command: prev.command, bindings: bindings,
                        score: min(prev.score, onSite.score), literalCount: prev.literalCount,
                        pattern: prev.pattern, runnerUps: prev.runnerUps)
                } else {
                    out[out.count - 1] = onSite
                }
                continue
            }
            out.append(part)
        }
        return out
    }

    /// One plan from several matches; each clause waits for the previous one.
    public func plan(forSequence parts: [LibraryMatch], inputText: String, catalog: AppCatalog) -> ExecutionPlan {
        var steps: [PlanStep] = []
        var previous: [String] = []
        var says: [String] = []
        var risk: RiskClass?
        for (n, m) in parts.enumerated() {
            let p = plan(for: m, inputText: inputText, catalog: catalog)
            let prefix = "c\(n)_"
            for s in p.steps {
                let deps = s.dependsOn.isEmpty ? previous : s.dependsOn.map { prefix + $0 }
                steps.append(PlanStep(id: prefix + s.id, action: s.action, dependsOn: deps, description: s.description))
            }
            previous = p.steps.map { prefix + $0.id }
            if let s = p.say { says.append(s) }
            switch (risk, p.declaredRisk) {
            case (.forbidden, _), (_, .forbidden): risk = .forbidden
            case (.requiresConfirmation, _), (_, .requiresConfirmation): risk = .requiresConfirmation
            default: risk = risk ?? p.declaredRisk
            }
        }
        let id = parts.map { $0.command.id }.joined(separator: "+")
        return ExecutionPlan(
            inputText: inputText, routeName: id, confidence: parts.map(\.score).min() ?? 0, steps: steps,
            commandID: id, say: says.isEmpty ? nil : says.joined(separator: " · "), declaredRisk: risk
        )
    }
}

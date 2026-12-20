import Foundation

// Two commands in one breath: «сделай экран потемнее и звук потише», «открой почту, потом календарь».
// The phrase is cut at «и / а / потом / затем / then / and» or at a comma; every part must be a confident library match by itself.

extension CommandLibrary {
    static let clauseJoiners: Set<String> = ["и", "а", "потом", "затем", "then", "and"]
    static let leadingJoiners: Set<String> = ["и", "а", "потом", "затем", "then", "and", "ещё", "еще", "дальше", "далее", "also"]
    static let partScore = 0.9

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
                if between.contains(",") { cuts.append((i, i)) }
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
            if best == nil || floor > best!.floor + 0.001 || (abs(floor - best!.floor) <= 0.001 && total > best!.total) {
                best = (parts, floor, total)
            }
        }
        return best?.parts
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

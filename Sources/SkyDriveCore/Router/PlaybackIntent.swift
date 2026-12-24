import Foundation

/// A request to play a search result, with the selection kept out of the search text.
struct PlaybackIntent: Sendable {
    let search: String
    let ordinal: Int

    static func selection(_ text: String) -> PlaybackIntent? {
        let u = Utterance(text)
        let words = u.words
        guard words.count >= 4, words.count <= 60 else { return nil }
        let i = words.count - (["видео", "ролик", "результат"].contains(words.last?.token.norm ?? "") ? 3 : 2)
        guard i >= 2, !words[i].quoted, !words[i + 1].quoted,
              ["включи", "запусти", "воспроизведи", "проиграй", "play"].contains(words[i].token.norm),
              let n = NumberWords.parse(u.tokens[(i + 1)...]), n.used == 1, (1...10).contains(n.value) else { return nil }
        var cut = i
        while cut > 0, CommandLibrary.clauseJoiners.contains(words[cut - 1].token.norm) { cut -= 1 }
        guard cut > 0, cut < i || (text as NSString).substring(with: NSRange(
            location: words[i - 1].end, length: words[i].start - words[i - 1].end)).contains(",") else { return nil }
        return PlaybackIntent(search: u.rawSpan(0, cut), ordinal: n.value)
    }
}

extension PlaybackIntent {
    /// An ordinal without a correction marker cannot select an item from old history.
    static func ordinal(_ text: String) -> (index: Int, correction: Bool)? {
        let tokens = Utterance(SpeechTextProcessor.withoutAddress(text)).tokens
        guard let last = tokens.last, let number = NumberWords.ordinal(last) else { return nil }
        let prefix = tokens.dropLast().map(\.norm)
        if prefix.isEmpty { return (number, false) }
        guard [["нет"], ["нет", "лучше"], ["нет", "включи"]].contains(prefix) else { return nil }
        return (number, true)
    }

    /// Reuse the library's site and query slots. The provider cannot substitute a
    /// different app, host or search term simply by suggesting a plausible link.
    func goal(catalog: AppCatalog, library: CommandLibrary) -> PlaybackGoal? {
        let router = CommandRouter(catalog: catalog, library: library)
        guard let plan = router.route(search), (1...2).contains(plan.steps.count),
              case .openURL(let url, let specified) = plan.steps.last?.action,
              let query = PlaybackGoal.searchTerm(url.absoluteString) else { return nil }
        var browser = specified
        if plan.steps.count == 2 {
            guard case .openApp(let app) = plan.steps.first?.action, app.isWebBrowser,
                  specified == nil || specified?.bundleID == app.bundleID else { return nil }
            browser = app
        }
        return PlaybackGoal(app: browser, url: url, query: query, ordinal: ordinal)
    }
}

struct PlaybackGoal: Sendable, Equatable {
    let app: AppEntry?
    let url: URL
    let query: String
    let ordinal: Int

    static func youtube(_ raw: String) -> URLComponents? {
        guard TabDestination.allowed(raw), let c = URLComponents(string: raw), c.scheme == "https", c.port == nil,
              ["youtube.com", "www.youtube.com", "m.youtube.com"].contains(c.host?.lowercased()) else { return nil }
        return c
    }

    static func searchTerm(_ raw: String) -> String? {
        guard var c = youtube(raw), c.path == "/results" else { return nil }
        c.percentEncodedQuery = c.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%20")
        let terms = c.queryItems?.filter { $0.name == "search_query" } ?? []
        guard terms.count == 1, let term = terms.first?.value, !term.isEmpty else { return nil }
        return term
    }

    static func videoID(_ raw: String) -> String? {
        guard let c = youtube(raw), c.path == "/watch" else { return nil }
        let ids = c.queryItems?.filter { $0.name == "v" } ?? []
        guard ids.count == 1, let id = ids.first?.value, id.count == 11,
              id.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-" || $0 == "_") }) else { return nil }
        return id
    }

    func matches(_ raw: String) -> Bool {
        guard let term = Self.searchTerm(raw) else { return false }
        func content(_ text: String) -> [String] {
            var words = RuMorph.tokenize(text)
            if words.count > 2, ["видео", "ролик", "лекцию", "фильм"].contains(words[0].norm),
               ["про", "о", "об"].contains(words[1].norm) { words.removeFirst(2) }
            return words.map { $0.norm.count > 4 ? $0.stem : $0.norm }
        }
        return !content(term).isEmpty && content(term) == content(query)
    }
}

extension PlaybackGoal {
    /// With no provider, the explicit site, query and ordinal already describe every
    /// step. The same actor, observation and player checks serve both routes.
    func plan(for text: String, prefix: String = "") -> ExecutionPlan {
        var steps: [PlanStep] = []
        if let app { steps.append(PlanStep(id: prefix + "browser", action: .openApp(app), description: "Открываю \(app.displayName)")) }
        var search = PlanStep(id: prefix + "search", action: .openURL(url, inApp: app), dependsOn: steps.map(\.id), description: "Ищу видео")
        search.searchGoal = self
        steps.append(search)
        var read = PlanStep(id: prefix + "results", action: .op(OpCall("ax.observe")), dependsOn: [prefix + "search"], description: "Проверяю выдачу")
        read.searchGoal = self
        var pick = PlanStep(id: prefix + "play", action: .op(OpCall("ax.play_result")), dependsOn: [prefix + "results"], description: "Включаю ролик №\(ordinal)")
        pick.searchGoal = self
        return ExecutionPlan(inputText: text, routeName: "web.play_result", confidence: 1, steps: steps + [read, pick])
    }
}

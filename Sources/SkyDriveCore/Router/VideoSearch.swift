import Foundation

/// Only remove the command around a topic. Names and quoted text come from the original string.
enum VideoSearch {
    struct Request {
        let query: String
        let app: AppEntry?
        let play: Bool

        func plan(_ text: String) -> ExecutionPlan? {
            guard let url = VideoSearch.url(query) else { return nil }
            if play { return PlaybackGoal(app: app, url: url, query: query, ordinal: 1).plan(for: text) }
            let step = PlanStep(id: "video", action: .openURL(url, inApp: app), description: "Ищу видео на YouTube")
            return ExecutionPlan(inputText: text, routeName: "web.youtube_video", confidence: 1, steps: [step])
        }
    }

    enum Match { case other, unclear, request(Request) }
    static let sites: Set<String> = ["youtube", "ютуб", "ютубе", "ютюб", "ютюбе", "ютьюб", "ютьюбе"]
    static let nouns: Set<String> = ["видео", "видеоролик", "ролик", "ролики", "видос", "видосы", "видосик", "видеоклип", "клип"]
    static let searches: Set<String> = ["найди", "поищи", "покажи", "подбери", "найти", "показать"]
    static let starts: Set<String> = ["включи", "запусти", "вруби", "поставь", "воспроизведи", "проиграй"]
    private static let filler: Set<String> = ["какой-нибудь", "какое-нибудь", "какие-нибудь", "какой-то", "какое-то",
                                             "интересный", "интересное", "интересные", "мне", "пожалуйста", "любой", "любое"]
    private static let recent: Set<String> = ["новое", "новый", "свежее", "свежий", "последнее", "последний"]
    private static let otherSites: Set<String> = ["rutube", "рутуб", "рутубе", "tiktok", "тикток", "тиктоке",
                                                  "vimeo", "вк", "vk", "spotify", "спотифай", "soundcloud"]
    private static let ambiguous: Set<String> = ["чтобы", "которое", "который", "которые", "которую", "котором",
                                                 "можно", "понравится", "затем", "потом", "выбери", "подойдет", "что-нибудь"]

    static func url(_ query: String) -> URL? {
        guard !query.isEmpty, query.count <= 240, !query.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) else { return nil }
        return URL(string: "https://www.youtube.com/results?search_query=" + CommandLibrary.percentEncode(query))
    }

    static func isSentence(_ query: String) -> Bool {
        let range = NSRange(query.startIndex..., in: query)
        let literal = SimpleCommand.quoted.stringByReplacingMatches(in: query, range: range, withTemplate: " ")
        if SimpleCommand.swallowedInstruction.firstMatch(in: literal, range: NSRange(literal.startIndex..., in: literal)) != nil { return true }
        let terms = Utterance(query).words.map { $0.quoted ? "" : $0.token.norm }
        guard let first = terms.first else { return true }
        if searches.contains(first) || starts.contains(first) || ["открой", "пожалуйста", "найти", "хочу"].contains(first) { return true }
        for (i, term) in terms.enumerated() {
            if ambiguous.contains(term) || term.contains("нибудь") || (i > 0 && sites.contains(term) && ["на", "в"].contains(terms[i-1])) { return true }
            if i > 0, ["и", "затем", "потом"].contains(terms[i-1]),
               starts.contains(term) || searches.contains(term) || SimpleCommand.thinkingVerbs.contains(term) ||
               ["открой", "нажми", "отправь", "поставь", "прокрути", "закрой"].contains(term) { return true }
        }
        return false
    }

    /// The model supplies text only. The browser, service and result number
    /// belong to the user's command, never to extra tool arguments.
    static func playback(_ query: String, for text: String, catalog: AppCatalog) -> PlaybackGoal? {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let spoken = Utterance(text).words.filter { !$0.quoted }
        let context = spoken.map { $0.token.norm }
        // A first-result tool cannot honor "включи второе видео". Leave
        // numbered choices to the existing result picker. Quoted titles are data.
        for i in spoken.indices where (NumberWords.ordinal(spoken[i].token) ?? 1) > 1 {
            if i + 1 < context.count, nouns.contains(context[i+1]) || ["результат", "video"].contains(context[i+1]) { return nil }
            if i > 0, starts.contains(context[i-1]) || context[i-1] == "play" { return nil }
        }
        let words = Set(context)
        let video = !words.isDisjoint(with: nouns.union(sites).union(["video", "videos", "посмотреть", "музыку", "музычку", "песню"]))
        guard video, !EverydaySpeech.nonAction(EverydaySpeech.clean(text)),
              !EverydaySpeech.explanationOnly(text), !words.contains("не"), !words.contains("только"),
              words.isDisjoint(with: otherSites), !context.joined(separator: " ").contains("apple music"),
              !context.joined(separator: " ").contains("youtube music"),
              !words.isDisjoint(with: starts.union(["подбери", "выбери", "посоветуй", "play", "покажи", "порекомендуй"])) ||
                  JudgementGate.needsJudgement(text),
              !q.contains("://"), !q.lowercased().hasPrefix("www."), !isSentence(q),
              let url = url(q), PlaybackGoal.searchTerm(url.absoluteString) == q else { return nil }
        if let selected = PlaybackIntent.selection(text), selected.ordinal != 1 { return nil }
        let request = match(text, catalog: catalog)
        if case .request(let req) = request {
            guard req.play, let expected = self.url(req.query),
                  PlaybackGoal(app: req.app, url: expected, query: req.query, ordinal: 1).matches(url.absoluteString) else { return nil }
        }
        let range = NSRange(text.startIndex..., in: text)
        for literal in SimpleCommand.quoted.matches(in: text, range: range) {
            let quoted = (text as NSString).substring(with: literal.range)
            guard q.contains(quoted.dropFirst().dropLast()) else { return nil }
        }
        let named = context.indices.compactMap { i -> AppEntry? in
            guard i > 0, ["в", "через", "открой", "запусти", "in", "open"].contains(context[i-1]),
                  let app = catalog.bestMatch(for: context[i], threshold: 0.94)?.app, app.isWebBrowser else { return nil }
            return app
        }
        guard Set(named.map(\.bundleID)).count <= 1 else { return nil }
        let browser = named.first ?? catalog.app(bundleID: "com.brave.Browser")
        return PlaybackGoal(app: browser, url: url, query: q, ordinal: 1)
    }

    /// Recognize a single request. An unclear topic must not fall through to a greedy URL slot.
    static func match(_ text: String, catalog: AppCatalog) -> Match {
        guard text.count <= 800 else { return .other }
        guard text.firstMatch(of: /(?i)\b(?:видео\w*|ролик\w*|видос\w*|клип)\b/) != nil else { return .other }
        let utterance = Utterance(text)
        let words = utterance.words
        let tokens = words.map { $0.quoted ? "" : $0.token.norm }
        var i = 0, end = words.count
        while i < end, ["ну", "пожалуйста", "давай"].contains(tokens[i]) { i += 1 }
        guard i < end, searches.contains(tokens[i]) || starts.contains(tokens[i]) else { return .other }
        let action = tokens[i]
        i += 1
        var video = false, latest = false, choice = action == "подбери"
        var app: AppEntry?
        func site(at j: Int) -> Bool {
            j >= 0 && j + 1 < end && ["на", "в"].contains(tokens[j]) && sites.contains(tokens[j+1])
        }
        func browser(at j: Int) -> AppEntry? {
            guard j >= 0, j + 1 < end, ["через", "в"].contains(tokens[j]), !tokens[j+1].isEmpty,
                  let target = catalog.bestMatch(for: words[j+1].token.raw, threshold: 0.94)?.app,
                  target.isWebBrowser else { return nil }
            return target
        }
        while i < end {
            let word = tokens[i]
            if !video && nouns.contains(word) { video = true }
            else if !video && recent.contains(word) { latest = true }
            else if !video && ["какой", "какое", "какие"].contains(word), i + 1 < end, tokens[i+1] == "нибудь" {
                i += 1
                choice = true
            } else if !video && filler.contains(word) {
                if !["мне", "пожалуйста"].contains(word) { choice = true }
            } else if site(at: i) { i += 1 }
            else if let named = browser(at: i), app == nil { app = named; i += 1 }
            else { break }
            i += 1
        }
        guard video else {
            // Do not reinterpret file, page and explicitly named web searches as media requests.
            if !Set(tokens).isDisjoint(with: ["файл", "файлы", "папку", "странице", "гугле", "google", "документ"]) { return .other }
            return tokens.dropFirst(i).contains(where: nouns.contains) ? .unclear : .other
        }
        guard Set(tokens).isDisjoint(with: otherSites) else { return .unclear }
        while i < end {
            if tokens[end-1] == "пожалуйста" { end -= 1 }
            else if end - i >= 2, site(at: end-2) { end -= 2 }
            else if end - i >= 2, let named = browser(at: end-2), app == nil { app = named; end -= 2 }
            else { break }
        }
        guard i < end else { return .unclear }
        var prefix = ""
        if ["про", "о", "об"].contains(tokens[i]) { prefix = "видео " + tokens[i] + " "; i += 1 }
        else if i + 1 < end, tokens[i] == "на", tokens[i+1] == "тему" { prefix = "видео про "; i += 2 }
        else if latest && ["от", "у"].contains(tokens[i]) { i += 1 }
        guard i < end, end - i <= 16 else { return .unclear }
        let start = words[i-1].end
        let stop = end == words.count ? (text as NSString).length : words[end].start
        let topic = (text as NSString).substring(with: NSRange(location: start, length: stop - start))
            .trimmingCharacters(in: .whitespacesAndNewlines.union(CharacterSet(charactersIn: ",.?!:")))
        guard !topic.isEmpty, !isSentence(topic),
              !tokens[i..<end].contains(where: { SimpleCommand.deictic.contains($0) || SimpleCommand.thinkingVerbs.contains($0) }),
              !["в", "на", "через", "для", "из", "и", "с"].contains(tokens[i]),
              !topic.contains("://"), !topic.contains("\n"),
              topic.filter({ "«“".contains($0) }).count == topic.filter({ "»”".contains($0) }).count,
              topic.filter({ $0 == "\"" }).count.isMultiple(of: 2) else { return .unclear }
        let query = prefix + topic + (latest ? " новое" : "")
        let play = starts.contains(action) || choice
        let target = app ?? (play ? catalog.app(bundleID: "com.brave.Browser") : nil)
        return .request(Request(query: query, app: target, play: play))
    }
}

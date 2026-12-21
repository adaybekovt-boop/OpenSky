import Foundation

/// A message is a literal tail, never a second command. Only the user parser can
/// construct this intent, never a model-provided tool argument or a saved AX ref.
struct TelegramIntent: Sendable, Equatable {
    let recipient: String
    let text: String
    let send: Bool
    let app: AppEntry?
    var needsAttachment = false

    static let bundles = ["ru.keepcoder.Telegram", "com.tdesktop.Telegram", "org.telegram.desktop"]
    static func handles(_ bundle: String?) -> Bool {
        guard let bundle else { return false }
        return bundles.contains { $0.caseInsensitiveCompare(bundle) == .orderedSame }
    }

    static func parse(_ raw: String, catalog: AppCatalog) -> TelegramIntent? {
        let u = Utterance(raw)
        let words = u.words
        guard words.count >= 3, let first = words.firstIndex(where: { !SimpleCommand.fillers.contains($0.token.norm) }),
              !words[first].quoted else { return nil }
        var i = first
        var app: AppEntry?
        func telegram(_ token: Token) -> AppEntry? {
            guard let match = catalog.bestMatch(for: token.raw, threshold: 0.94), handles(match.app.bundleID) else { return nil }
            return match.app
        }
        if ["открой", "запусти"].contains(words[i].token.norm) {
            guard words.count > i + 3, let named = telegram(words[i + 1].token) else { return nil }
            app = named
            i += 2
            if CommandLibrary.clauseJoiners.contains(words[i].token.norm) { i += 1 }
        }
        guard i + 2 < words.count, !words[i].quoted else { return nil }
        let verb = words[i].token.norm
        guard ["напиши", "отправь", "пошли", "отправить", "написать"].contains(verb) else { return nil }
        if words[i + 1].token.norm == "в", let named = telegram(words[i + 2].token) {
            app = named
            i += 2
        }
        if i + 1 < words.count, words[i + 1].token.norm == "сообщение" { i += 1 }
        guard i + 2 < words.count, SlotResolver.looksLikeRecipient(words[i + 1].token),
              words[i + 2].quoted || !["сообщение", "смс", "в", "на", "ему", "ей"].contains(words[i + 2].token.norm) else { return nil }
        let name = words[i + 1].token.raw
        var tail = (raw as NSString).substring(from: words[i + 1].end).trimmingCharacters(in: .whitespacesAndNewlines)
        let literal = words[i + 2].quoted || tail.hasPrefix(":") || tail.hasPrefix("«") || tail.hasPrefix("\"")
        if tail.hasPrefix(":") || tail.hasPrefix(",") { tail.removeFirst(); tail = tail.trimmingCharacters(in: .whitespaces) }
        if tail.count >= 2, (tail.hasPrefix("«") && tail.hasSuffix("»")) || (tail.hasPrefix("\"") && tail.hasSuffix("\"")) {
            tail = String(tail.dropFirst().dropLast())
        }
        guard !tail.isEmpty else { return nil }
        var intent = TelegramIntent(recipient: name, text: tail, send: !verb.hasPrefix("напи"), app: app)
        if intent.send && !literal {
            intent.needsAttachment = EverydaySpeech.clean(tail).firstMatch(
                of: /^(?:(?:этот|это|эту|тот|ту|вот|мой|мою|последн\w*|вчерашн\w*|выделенн\w*|загруженн\w*) )*(?:файл\w*|документ\w*|фотографи\w*|фото|видео|скриншот\w*|вложени\w*|картинк\w*|архив)\b/) != nil
        }
        return intent
    }

    /// Full names only. A dative ending may differ, a shared prefix is insufficient.
    func matches(_ label: String) -> Bool {
        let name = RuMorph.normalizeWord(label)
        let asked = RuMorph.normalizeWord(recipient)
        if name == asked { return true }
        guard asked.count >= 3, !name.contains(" ") else { return false }
        let stem = String(asked.dropLast())
        switch asked.last {
        case "е": return name == stem + "а" || name == stem + "я"
        case "и": return name == stem + "я"
        case "у": return name == stem
        case "ю": return name == stem + "й" || name == stem + "ь"
        default: return false
        }
    }

    func plan(_ raw: String) -> ExecutionPlan {
        if needsAttachment {
            let why = "Прикрепи файл в Telegram вручную. Сообщение не отправлено."
            return ExecutionPlan(inputText: raw, routeName: "safety.manual", confidence: 1,
                                 steps: [PlanStep(action: .blockedAction(reason: why), description: why)])
        }
        var steps: [PlanStep] = []
        if let app { steps.append(PlanStep(id: "chat-app", action: .openApp(app), description: "Открываю Telegram")) }
        let route = send ? "telegram.send" : "telegram.draft"
        var step = PlanStep(id: "compose", action: .op(OpCall(route)), dependsOn: steps.map(\.id),
                            description: send ? "Проверяю получателя перед отправкой" : "Готовлю черновик в Telegram")
        step.message = self
        return ExecutionPlan(inputText: raw, routeName: route, confidence: 1, steps: steps + [step])
    }
}

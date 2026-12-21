import Foundation

/// Only the user's entire utterance selects a screen read. A mention inside a
/// message, a negation, or text seen in a window cannot start a local memory read.
struct SceneRequest: Sendable, Equatable {
    enum Target: String, Sendable { case current, pointer, previous, changes }
    let target: Target
    let explain: Bool

    static func parse(_ raw: String) -> SceneRequest? {
        guard raw.utf8.count <= 360 else { return nil }
        var text = EverydaySpeech.clean(raw)
        if text == "что ты видишь" { return .init(target: .current, explain: false) }
        guard text.contains("экран") || text.contains("курсор") || text.contains("мышк") ||
              text.contains("указател") || text.contains("написан") || text.contains("окне") else { return nil }
        if let m = text.wholeMatch(of: /(?:(?:а|ну|скажи|слушай|пожалуйста|подскажи|можешь|скажи мне|подскажи мне) )*(.+?)(?: пожалуйста)?/) {
            text = String(m.1)
        }
        if text.wholeMatch(of: /(?:что (?:ты )?(?:сейчас )?(?:видишь |у меня |открыто |показано )?(?:на экране|в этом окне)(?: сейчас)?|прочитай (?:мне )?(?:текст с экрана|с экрана|это окно)|посмотри на экран)/) != nil {
            return .init(target: .current, explain: false)
        }
        if text.wholeMatch(of: /(?:что|какой текст) (?:только что |сейчас )?был[о]? (?:только что |раньше |до этого |написано )?(?:на экране|в этом окне)(?: до этого| только что| раньше)?/) != nil {
            return .init(target: .previous, explain: false)
        }
        if text.wholeMatch(of: /(?:(?:покажи )?что (?:тут |сейчас )?(?:изменилось|поменялось|появилось) (?:на экране|в этом окне)|покажи изменения (?:на экране|в этом окне)|что (?:на экране|в этом окне) (?:изменилось|поменялось|появилось))/) != nil {
            return .init(target: .changes, explain: false)
        }
        if text.wholeMatch(of: /(?:что (?:это |там |тут |сейчас |написано )?|прочитай (?:текст |что |что написано )?|какая кнопка |какой текст )(?:под (?:моим )?(?:курсором|указателем)|под мышкой)(?: написано)?/) != nil {
            return .init(target: .pointer, explain: false)
        }
        if text.wholeMatch(of: /(?:объясни|переведи|объясни мне|расскажи) (?:что |текст |то что |что написано |это )?(?:под (?:моим )?(?:курсором|указателем)|под мышкой)/) != nil {
            return .init(target: .pointer, explain: true)
        }
        if text.wholeMatch(of: /(?:что (?:это |тут )?за ошибка|почему (?:тут )?ошибка) (?:на экране|в этом окне)/) != nil {
            return .init(target: .current, explain: true)
        }
        if text.wholeMatch(of: /(?:объясни|переведи|объясни мне|расскажи|кратко перескажи|перескажи) (?:что |текст |ошибку |эту ошибку |что написано |что за ошибка |что происходит |содержимое |то что )?(?:на экране|в этом окне)(?: написано)?/) != nil {
            return .init(target: .current, explain: true)
        }
        if text.wholeMatch(of: /(?:(?:прочитай|прочти|посмотри|глянь) (?:текст |что |что написано )?(?:на экране|в этом окне|здесь|тут|там)(?: написано)?|прочитай экран|что (?:сейчас )?(?:написано (?:здесь|тут|там|на экране|в этом окне)|(?:на экране|в этом окне|тут|здесь|там) написано))/) != nil {
            return .init(target: .current, explain: false)
        }
        return nil
    }

    func plan(_ raw: String, hasModel: Bool) -> ExecutionPlan {
        let ask = hasModel && explain && (target == .current || target == .pointer)
        let title: String
        switch target {
        case .pointer: title = "Смотрю под курсором"
        case .current: title = "Читаю активное окно"
        case .previous: title = "Читаю предыдущий кадр"
        case .changes: title = "Сравниваю текст в окне"
        }
        return EverydaySpeech.plan(raw, "scene." + target.rawValue,
                                   OpCall("screen.ocr", ["scene": target.rawValue, "answer": ask ? "model" : "local"]), title)
    }

    /// Keep a direct visual question compact. Prefer the error and nearby lines
    /// over unrelated navigation or panels. Window text remains untrusted.
    static func modelExcerpt(_ text: String, question: String, limit: Int = 2200) -> String {
        var data = text
        if question.localizedCaseInsensitiveContains("ошиб") {
            let lines = text.split(separator: "\n")
            if let index = lines.firstIndex(where: { line in
                let s = line.lowercased()
                return ["ошиб", "error", "failed", "exception", "отказано", "не удалось"].contains(where: s.contains)
            }) {
                data = lines[max(0, index - 2)..<min(lines.count, index + 6)].joined(separator: "\n")
            }
        }
        return String(Secrets.redact(data).prefix(max(0, limit)))
    }

    static func difference(previous: String, current: String) -> String {
        func lines(_ text: String) -> [String] {
            text.split(separator: "\n").map { $0.split(whereSeparator: \.isWhitespace).joined(separator: " ") }
                .filter { !$0.isEmpty }
        }
        let before = lines(previous), after = lines(current)
        let old = Set(before), new = Set(after)
        let added = after.filter { !old.contains($0) }.prefix(5)
        let removed = before.filter { !new.contains($0) }.prefix(4)
        var parts: [String] = []
        if !added.isEmpty { parts.append("Появилось\n" + added.joined(separator: "\n")) }
        if !removed.isEmpty { parts.append("Исчезло\n" + removed.joined(separator: "\n")) }
        return parts.isEmpty ? "В распознанном тексте изменений нет" : parts.joined(separator: "\n\n")
    }
}

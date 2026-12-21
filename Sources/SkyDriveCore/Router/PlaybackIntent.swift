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

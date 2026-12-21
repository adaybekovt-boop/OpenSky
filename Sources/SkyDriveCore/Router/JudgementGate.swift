import Foundation

/// Requests that leave the choice to the agent: «найди мне какой-нибудь видос, который я могу посмотреть»,
/// «посоветуй что почитать». A template would paste such words into a search box literally; with a model
/// configured they go to it, so it can open the site, look at what is there and pick.
public enum JudgementGate {
    /// Substrings of the lowercased phrase («ё» → «е»). Indefinite pronouns, asking for advice, «for me to watch».
    static let markers: [String] = [
        "нибудь", "какой-то", "какую-то", "какое-то", "какие-то", "что-то интересн",
        "посоветуй", "порекомендуй", "подбери", "подскажи что", "подскажи какой", "подскажи какую",
        "на твой вкус", "на свой вкус", "на твое усмотрение", "на свое усмотрение", "сам выбери", "выбери сам",
        "выбери мне", "выбери что", "интересн", "что посмотреть", "что почитать", "что послушать", "что поиграть",
        "чем заняться", "я могу посмотреть", "я мог бы посмотреть", "можно посмотреть", "мне понравится",
        "что-нибудь посмотреть", "что нибудь посмотреть", "что-нибудь почитать", "что нибудь почитать",
        "что-нибудь послушать", "что нибудь послушать", "как думаешь", "как ты думаешь",
        "something", "anything", "recommend", "suggest", "pick a", "pick one", "for me to watch", "worth watching",
    ]

    public static func needsJudgement(_ text: String) -> Bool {
        let t = text.lowercased().replacingOccurrences(of: "ё", with: "е")
        return markers.contains { t.contains($0) }
    }
}

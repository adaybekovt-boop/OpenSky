import Foundation

/// How long a pause ends the phrase, chosen from what was already heard.
/// «пауза» needs no 450 ms wait; «открой папку и…» needs more than that, or the phrase is cut in two.
public enum EndpointPolicy {
    public enum Kind: String, Sendable {
        /// A short command the router already understands: end it as soon as the user stops.
        case fast
        /// A complete local command that may still take a short correction.
        case recognized
        case normal
        /// A long request for the model: people pause to think in the middle of it.
        case extended
        /// It ends on «и», «в», «чтобы»: more is coming.
        case incomplete
    }

    /// Nouns that often take a complement («открой настройки [звука]») but are a whole command on their own:
    /// a longer pause, not the long wait for a dangling «и».
    static let openEnded: Set<String> = ["папку", "настройки", "ролик", "видео", "сайт", "кнопку"]

    private static let sides: Set<String> = ["слева", "справа"]

    public static func kind(text: String, plan: ExecutionPlan?) -> Kind {
        // ASR may emit a period on every interim, even in the middle of a sentence.
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines.union(.punctuationCharacters))
        let tokens = FuzzyMatcher.normalize(text).split(separator: " ").map(String.init)
        let words = tokens.count
        if words == 0 { return .normal }
        // Wait across «Safari слева, … а заметки справа».
        if let last = tokens.last, sides.contains(last) {
            return tokens.contains(last == "слева" ? "справа" : "слева") ? .recognized : .extended
        }
        // Keep the long pause while the user lists steps. A guided question or an edit
        // has a shorter turn boundary than an open list.
        if VoiceRoutines.isTeaching(text) {
            if SpeechTextProcessor.isLikelyIncomplete(text) { return .incomplete }
            let command = VoiceRoutines.key(SpeechTextProcessor.withoutAddress(text))
            if command == "научись новой команде" { return .normal }
            if command.hasPrefix("поменяй ") || command.hasPrefix("измени ") ||
                (command.hasPrefix("запомни ") && command.contains(" как ")) { return .extended }
            return .incomplete
        }
        if let last = tokens.last, openEnded.contains(last) { return .extended }
        if SpeechTextProcessor.isLikelyIncomplete(text) { return .incomplete }
        // A new folder or file takes its name from the end of the phrase, and people add to it after a pause
        // («создай папку тест … и сегодняшнюю дату»): never the short wait, even for a known command.
        if let plan, plan.steps.contains(where: Self.namesSomething) { return .extended }
        if let plan, plan.routeName.hasPrefix(RoutineCompiler.idPrefix) { return .recognized }
        // A number alone may be followed by the unit («пять … секунд»).
        if let plan, plan.steps.contains(where: {
            if case .op(let op) = $0.action { return op.name == "timer.start" }
            return false
        }), let last = tokens.last, !["секунду", "секунды", "секунд", "минуту", "минуты", "минут",
                                 "час", "часа", "часов", "полчаса", "полчасика"].contains(last) {
            return .normal
        }
        // Leave room for «нет, лучше Safari» and a trailing city or date.
        if let plan, plan.steps.contains(where: { step in
            switch step.action {
            case .openApp, .hideApp: return true
            case .op(let op): return ["weather.get","schedule.read","timer.start"].contains(op.name)
            default: return false
            }
        }) { return .recognized }
        if plan != nil, words <= 4 { return .fast }
        if words >= 10 || (plan == nil && words >= 4) { return .extended }
        return .normal
    }

    static func namesSomething(_ step: PlanStep) -> Bool {
        guard case .op(let call) = step.action else { return false }
        return call.name.hasPrefix("fs.new") || ["notes.new", "reminders.add"].contains(call.name) || call["pendingTitle"] != nil
    }

    public static func silenceMs(_ kind: Kind, base: Double) -> Double {
        switch kind {
        case .fast: return min(base, 256)
        case .recognized: return min(base, 352)
        case .normal: return base
        case .extended: return max(base, 850)
        case .incomplete: return max(base, 1300)
        }
    }

    /// Each interim pass reads the whole phrase again, so its cost grows with the phrase: long phrases are read less often.
    public static func interimIntervalMs(bufferSeconds: Double, base: Double) -> Double {
        let scaled: Double
        switch bufferSeconds {
        case ..<3: scaled = 300
        case ..<6: scaled = 400
        case ..<10: scaled = 600
        default: scaled = 800
        }
        return max(base, scaled)
    }
}

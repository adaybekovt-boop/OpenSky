import Foundation

/// «да» / «нет» said aloud. Careful on purpose: a stray «да» inside a long sentence is not an answer.
public enum YesNo {
    static let yes: Set<String> = [
        "да", "ага", "угу", "давай", "ок", "окей", "хорошо", "подтверждаю", "подтверди", "подтвердить", "отправляй", "отправь", "отправить",
        "делай", "конечно", "верно", "валяй", "yes", "yeah", "yep", "ok", "okay", "confirm", "sure", "go",
        // How people who work with code say it: «аппрувни», «заапрувь», «закоммить».
        "аппрувни", "апрувни", "аппрув", "апрув", "аппрувь", "апрувь", "заапрувь", "заапрувить", "approve", "approved",
        "закоммить", "закоммитить", "коммить", "lgtm",
    ]
    static let no: Set<String> = [
        "нет", "не", "отмена", "отмени", "отменить", "стоп", "отбой", "отставить", "никогда", "ни", "no", "cancel", "stop", "nope",
        "реджект", "реджектни", "отклони", "отклоняю", "reject", "deny", "decline",
    ]

    /// Words that may stand next to «да» without changing it: «да, пожалуйста», «да, отправляй».
    static let neutral: Set<String> = ["пожалуйста", "конечно", "уже", "можно", "please", "so", "just"]

    public enum Reply: Sendable, Equatable {
        case yes, no
        /// «да, но позже», «да подожди», «хорошо, а куда»: about the question, but not a clear «да». The question stays open.
        case unclear
        /// No yes/no word at all: a new command.
        case notAnswer
    }

    public static func classify(_ text: String) -> Reply {
        let tokens = RuMorph.tokenize(text).map(\.norm)
        guard !tokens.isEmpty else { return .notAnswer }
        let hasNo = tokens.contains { no.contains($0) }
        let hasYes = tokens.contains { yes.contains($0) }
        if hasNo {
            guard tokens.count <= 4 else { return hasYes ? .unclear : .notAnswer }
            // «не надо», «нет, не отправляй» are a no; «No remote.» (the recogniser hearing noise) is not.
            let latinStray = tokens.contains { t in !no.contains(t) && !yes.contains(t) && !neutral.contains(t) && !t.contains(where: isCyrillic) }
            return latinStray ? .unclear : .no
        }
        guard hasYes else { return .notAnswer }
        // A yes counts only when every word is a yes or a neutral word.
        return tokens.allSatisfy({ yes.contains($0) || neutral.contains($0) }) && tokens.count <= 4 ? .yes : .unclear
    }

    static func isCyrillic(_ c: Character) -> Bool { c.unicodeScalars.allSatisfy { (0x0400...0x04FF).contains($0.value) } }

    /// What the recogniser makes of noise while the user speaks Russian: «Yeah, yeah.», «Uh uh», «No key.» — words with
    /// no Cyrillic letter at all, or one or two words that are neither «да» nor «нет». It must not answer an open question.
    public static func isStrayHearing(_ text: String) -> Bool {
        let c = classify(text)
        let letters = text.filter(\.isLetter)
        let latinOnly = !letters.isEmpty && !letters.contains(where: isCyrillic)
        // The Russian recogniser hears noise as «Yeah», «Yes»: from the microphone only "OK" (its spelling of «окей»)
        // says yes in Latin letters. "No", "Cancel", "Stop" still decline: a no from noise loses nothing.
        if c == .yes { return latinOnly && !RuMorph.tokenize(text).map(\.norm).allSatisfy { ["ok", "okay"].contains($0) } }
        guard c == .notAnswer || c == .unclear else { return false }
        if latinOnly { return true }
        // A short real command («громче», «открой почту») still closes the question and runs; only fillers are noise.
        let tokens = RuMorph.tokenize(text).map(\.norm)
        return !tokens.isEmpty && tokens.allSatisfy { fillers.contains($0) }
    }
    /// Microphone only. Punctuation and isolated letter fragments must never
    /// become actions, even while the confirmation UI is on screen.
    static func ignoreVoice(_ text: String, awaitingAnswer: Bool) -> Bool {
        let words = text.lowercased().split { !$0.isLetter && !$0.isNumber }
        guard !words.isEmpty else { return true }
        if words.contains(where: { $0.contains(where: \.isNumber) }) { return false }
        if words.allSatisfy({ $0.count == 1 || fillers.contains(String($0)) }) { return true }
        guard !awaitingAnswer else { return false }
        if words.allSatisfy({ $0.count == 1 || fillers.contains(String($0)) ||
            ["да", "ага", "угу", "ээ", "ах", "ох", "мм", "мгм"].contains($0) }) { return true }
        return isNoiseHearing(text)
    }

    /// With no question open: a short Latin-only phrase made only of the words noise turns into. «Open Safari» still runs.
    public static func isNoiseHearing(_ text: String) -> Bool {
        let letters = text.filter(\.isLetter)
        guard !letters.isEmpty, !letters.contains(where: isCyrillic) else { return false }
        let tokens = RuMorph.tokenize(text).map(\.norm)
        return !tokens.isEmpty && tokens.allSatisfy { noiseWords.contains($0) }
    }
    static let noiseWords: Set<String> = [
        "ye", "yeah", "yes", "yep", "no", "nope", "uh", "um", "uhm", "oh", "ah", "hmm", "mm", "mhm", "ok", "okay", "key", "remote",
        "hi", "hey", "bye", "thank", "thanks", "you", "the", "a", "so", "well", "right", "huh", "wow",
    ]
    static let fillers: Set<String> = ["ну", "мм", "ммм", "м", "эм", "э", "эээ", "а", "так", "хм", "ой", "вот"]

    /// «стоп», «хватит» while a question is open: not only «нет» to this step, the whole task ends.
    static let stopAll: Set<String> = ["стоп", "хватит", "остановись", "прекрати", "отбой", "стой", "stop", "abort"]
    public static func isStopAll(_ text: String) -> Bool {
        let tokens = RuMorph.tokenize(text).map(\.norm)
        return !tokens.isEmpty && tokens.count <= 3 && tokens.contains(where: stopAll.contains)
            && tokens.allSatisfy { stopAll.contains($0) || ["всё", "все", "уже", "пожалуйста", "нет"].contains($0) }
    }

    /// true = yes, false = no, nil = not a clear answer.
    public static func parse(_ text: String) -> Bool? {
        switch classify(text) {
        case .yes: return true
        case .no: return false
        case .unclear, .notAnswer: return nil
        }
    }
}

/// Where «да» comes from: the voice, Enter or the button. One question at a time; no answer in `timeout` seconds means «нет».
public final class ConfirmationBroker: ConfirmationProvider, Sendable {
    public enum Answer: Sendable, Equatable { case yes, no, timeout, cancelled }

    private struct Waiter {
        let id: Int
        let request: ConfirmationRequest
        let cont: CheckedContinuation<Answer, Never>
    }

    private struct State {
        var current: Waiter?
        var queue: [CheckedContinuation<Void, Never>] = []
        var held = false
        var nextID = 0
        var lastAnswer: Answer?
        /// Items of the open question the person has unticked (their positions in `ConfirmationRequest.items`).
        /// Whichever way the «да» comes (button, Return, voice), this is what it covers.
        var unticked: Set<Int> = []
        var onWaiting: (@Sendable (ConfirmationRequest) -> Void)?
        var onResolved: (@Sendable (Answer) -> Void)?
    }

    private let state = Guarded(State())
    public let timeout: TimeInterval

    /// A question is on screen: the app shows the card and, when the command was spoken, turns the microphone on for the answer.
    public var onWaiting: (@Sendable (ConfirmationRequest) -> Void)? {
        get { state.withLock { $0.onWaiting } }
        set { state.withLock { $0.onWaiting = newValue } }
    }
    /// The question is over (answered, timed out, cancelled): the card goes away.
    public var onResolved: (@Sendable (Answer) -> Void)? {
        get { state.withLock { $0.onResolved } }
        set { state.withLock { $0.onResolved = newValue } }
    }
    /// Last answer, for tests and the log.
    public var lastAnswer: Answer? { state.withLock { $0.lastAnswer } }

    public init(timeout: TimeInterval = 60) { self.timeout = timeout }

    public var pending: ConfirmationRequest? { state.withLock { $0.current?.request } }

    /// A capture belongs to one question, even if the next card has identical wording.
    var pendingID: Int? { state.withLock { $0.current?.id } }

    // MARK: ConfirmationProvider

    public func confirm(_ request: ConfirmationRequest) async -> Bool {
        await decide(request).approved
    }

    public func decide(_ request: ConfirmationRequest) async -> ConfirmationDecision {
        await acquire()
        defer { release() }
        let id = state.withLock { s in
            s.unticked = []
            s.nextID += 1
            return s.nextID
        }
        let answer = await withTaskCancellationHandler {
            await withCheckedContinuation { (cont: CheckedContinuation<Answer, Never>) in
                let (registered, shown) = state.withLock { s -> (Bool, (@Sendable (ConfirmationRequest) -> Void)?) in
                    guard !Task.isCancelled else { return (false, nil) }
                    s.current = Waiter(id: id, request: request, cont: cont)
                    return (true, s.onWaiting)
                }
                guard registered else { cont.resume(returning: .cancelled); return }
                if pendingID == id { shown?(request) }
                Task { [weak self, timeout] in
                    try? await Task.sleep(for: .seconds(timeout))
                    self?.resolve(id: id, .timeout)
                }
            }
        } onCancel: { [weak self] in self?.resolve(id: id, .cancelled) }
        let resolved: (@Sendable (Answer) -> Void)? = state.withLock { s in
            s.lastAnswer = answer
            return s.onResolved
        }
        let excluded = state.withLock { s in
            defer { s.unticked = [] }
            return s.unticked
        }
        resolved?(answer)
        let approved = answer == .yes && !Task.isCancelled
        return ConfirmationDecision(approved: approved, excluded: approved ? excluded : [])
    }

    /// The card reports every change of the ticks; they belong to the question that is open now.
    public func setUnticked(_ items: Set<Int>) { state.withLock { s in if s.current != nil { s.unticked = items } } }

    // MARK: answers

    /// Enter / the «Да» button / Esc / the «Нет» button.
    @discardableResult
    public func answer(yes: Bool) -> Bool { resolveCurrent(yes ? .yes : .no) }

    /// A spoken or typed phrase while a question is open. Returns true when the phrase was the answer and is used up.
    /// Any other phrase closes the question with «нет» (it is a new command) and is left for the router.
    /// `spoken`: from the microphone. Stray hearing (noise read as «Yeah», «No key») is used up and the card stays:
    /// only a clear «да» / «нет», the buttons or a real new command end the question.
    public func handleSpoken(_ text: String, spoken: Bool = false) -> Bool {
        guard let id = pendingID else { return false }
        return handleSpoken(text, spoken: spoken, for: id)
    }

    /// A mismatched answer is consumed and can neither dismiss a new card nor become a command.
    func handleSpoken(_ text: String, spoken: Bool, for id: Int) -> Bool {
        guard pendingID == id else { return true }
        if spoken, YesNo.ignoreVoice(text, awaitingAnswer: true) || YesNo.isStrayHearing(text) { return true }
        switch YesNo.classify(text) {
        case .yes: resolve(id: id, .yes); return true
        case .no: resolve(id: id, .no); return true
        case .unclear: return true
        case .notAnswer: return !resolve(id: id, .no)
        }
    }

    /// «Стоп», a new run, the app closing.
    public func cancel() { resolveCurrent(.cancelled) }

    // MARK: internals

    @discardableResult
    private func resolveCurrent(_ a: Answer) -> Bool {
        let w: Waiter? = state.withLock { s in let w = s.current; s.current = nil; return w }
        guard let w else { return false }
        w.cont.resume(returning: a)
        return true
    }

    @discardableResult
    private func resolve(id: Int, _ a: Answer) -> Bool {
        let w: Waiter? = state.withLock { s in
            guard let w = s.current, w.id == id else { return nil }
            s.current = nil
            return w
        }
        w?.cont.resume(returning: a)
        return w != nil
    }

    /// One question at a time: the gate is taken before the question is asked and handed to the next in line afterwards.
    private func acquire() async {
        await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
            let mustWait: Bool = state.withLock { s in
                if s.held { s.queue.append(c); return true }
                s.held = true
                return false
            }
            if !mustWait { c.resume() }
        }
    }

    private func release() {
        let next: CheckedContinuation<Void, Never>? = state.withLock { s in
            if s.queue.isEmpty { s.held = false; return nil }
            return s.queue.removeFirst()      // the gate stays taken and moves on
        }
        next?.resume()
    }
}

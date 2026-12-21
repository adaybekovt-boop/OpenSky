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
        if hasNo { return tokens.count <= 4 ? .no : (hasYes ? .unclear : .notAnswer) }
        guard hasYes else { return .notAnswer }
        // A yes counts only when every word is a yes or a neutral word.
        return tokens.allSatisfy({ yes.contains($0) || neutral.contains($0) }) && tokens.count <= 4 ? .yes : .unclear
    }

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

    // MARK: ConfirmationProvider

    public func confirm(_ request: ConfirmationRequest) async -> Bool {
        await acquire()
        defer { release() }
        state.withLock { $0.unticked = [] }
        let answer = await withTaskCancellationHandler {
            await withCheckedContinuation { (cont: CheckedContinuation<Answer, Never>) in
                // Stopped before the question was even put: nothing is shown, nobody waits a minute for an answer to nothing.
                if Task.isCancelled { cont.resume(returning: .cancelled); return }
                let (id, shown): (Int, (@Sendable (ConfirmationRequest) -> Void)?) = state.withLock { s in
                    s.nextID += 1
                    s.current = Waiter(id: s.nextID, request: request, cont: cont)
                    return (s.nextID, s.onWaiting)
                }
                shown?(request)
                Task { [weak self, timeout] in
                    try? await Task.sleep(for: .seconds(timeout))
                    self?.resolve(id: id, .timeout)
                }
            }
        } onCancel: { [weak self] in self?.resolveCurrent(.cancelled) }
        let resolved: (@Sendable (Answer) -> Void)? = state.withLock { s in
            s.lastAnswer = answer
            return s.onResolved
        }
        resolved?(answer)
        return answer == .yes
    }

    /// The card reports every change of the ticks; they belong to the question that is open now.
    public func setUnticked(_ items: Set<Int>) { state.withLock { s in if s.current != nil { s.unticked = items } } }

    public func decide(_ request: ConfirmationRequest) async -> ConfirmationDecision {
        let ok = await confirm(request)
        let items: Set<Int> = state.withLock { s in let u = s.unticked; s.unticked = []; return u }
        return ConfirmationDecision(approved: ok, excluded: ok ? items : [])
    }

    // MARK: answers

    /// Enter / the «Да» button / Esc / the «Нет» button.
    @discardableResult
    public func answer(yes: Bool) -> Bool { resolveCurrent(yes ? .yes : .no) }

    /// A spoken phrase while a question is open. Returns true when the phrase was the answer and is used up.
    /// Any other phrase closes the question with «нет» (it is a new command) and is left for the router.
    public func handleSpoken(_ text: String) -> Bool {
        guard pending != nil else { return false }
        switch YesNo.classify(text) {
        case .yes: resolveCurrent(.yes); return true
        case .no: resolveCurrent(.no); return true
        case .unclear: return true          // used up; the card stays and waits for a plain «да» or «нет»
        case .notAnswer: resolveCurrent(.no); return false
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

    private func resolve(id: Int, _ a: Answer) {
        let w: Waiter? = state.withLock { s in
            guard let w = s.current, w.id == id else { return nil }
            s.current = nil
            return w
        }
        w?.cont.resume(returning: a)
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

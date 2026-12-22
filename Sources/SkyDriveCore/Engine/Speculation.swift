import AppKit
import Foundation

// Speculative execution: while the user is still speaking, the interim transcripts the voice loop already
// produces (no extra ASR pass, no model call) are turned into a preliminary plan, and only its harmless,
// reversible part runs early. The final transcript then goes the normal way (router → memory → model) and is
// reconciled with what was already done.

/// The only things allowed before the speech ends. Anything else (typing, files, sending, closing, clicking)
/// waits for the final command.
public enum SpeculativeKind: Sendable, Equatable {
    /// Launch an unambiguously named app quietly (no activation, no pointer flight, no Spotlight typing).
    case openApp(AppEntry)
    /// Read-only list of the tabs of a running Chromium browser (`browser` as in the op args, "auto" for the front one).
    case listTabs(browser: String)
    /// Accessibility tree of the front window.
    case readWindow
    /// Accessibility lookup of a named element in the front window. Nothing is clicked.
    case findElement(String, role: String?)

    public var key: String {
        switch self {
        case .openApp(let a): return "open:\(a.bundleID.lowercased())"
        case .listTabs(let b): return "tabs:\(b.lowercased())"
        case .readWindow: return "ax.window"
        case .findElement(let q, _): return "ax.find:\(FuzzyMatcher.normalize(q))"
        }
    }

    /// Everything but a launch only reads.
    public var isReadOnly: Bool {
        if case .openApp = self { return false }
        return true
    }

    var readsWindow: Bool {
        switch self {
        case .readWindow, .findElement: return true
        default: return false
        }
    }

    /// The engine action with the same effect, for the engine's own risk table.
    var equivalentAction: StepAction {
        switch self {
        case .openApp(let a): return .openApp(a)
        case .listTabs(let b): return .op(OpCall("br.tabs.list", ["browser": b]))
        case .readWindow, .findElement: return .captureWindowSnapshot(maxElements: 300)
        }
    }
}

/// One speculative step that ran (or was refused at the last moment).
public struct SpeculativeRecord: Sendable {
    public let kind: SpeculativeKind
    /// The plan version that produced it.
    public let revision: Int
    public let startedAt: ContinuousClock.Instant
    public let finishedAt: ContinuousClock.Instant
    public let ok: Bool
    public let summary: String
    /// openApp only: the app was not running before speculation launched it (undo = hide it).
    public let launchedApp: Bool
    public let result: HandActionResult?
    /// openApp: the process speculation launched, so an undo never touches another instance.
    public var pid: pid_t? = nil
    public var launchDate: Date? = nil
    /// Window reads: the staged read (kept out of the live ref table) the final command may adopt.
    public var stagedID: UUID? = nil

    public var snapshot: WindowSnapshot? { result?.snapshot }
}

/// Lock-protected token shared by the voice loop and the engine: the engine checks it synchronously right
/// before every speculative side effect, so a self-correction or a stop can never lose a race to a hand call.
public final class SpeculationGate: Sendable {
    private struct State {
        var current = 0
        var open = true
    }
    private let state = Guarded(State())

    public init() {}

    func reset() { state.withLock { $0 = State() } }
    func set(revision: Int) { state.withLock { $0.current = revision } }
    /// Speech is over or the capture was dropped: no more speculative effects.
    func close() { state.withLock { $0.open = false } }

    public func allows(_ revision: Int) -> Bool { state.withLock { $0.open && revision == $0.current } }
}

// MARK: - local intent → preliminary plan

public enum SpeculativeIntent: Sendable, Equatable {
    /// Nothing to start early; the current plan version stays as it is.
    case none
    /// A self-correction, a negation, a hedge or a withdrawal was heard: the current version is void.
    case invalidate(String)
    case steps([SpeculativeKind])
}

public enum SpeculativePlanner {
    /// Last word that means the speaker is about to correct or take back what was said.
    static let hesitation: Set<String> = [
        "нет", "ой", "точнее", "вернее", "подожди", "погоди", "стой", "стоп", "отмена", "отмени", "отбой", "или",
    ]
    /// Words that make a phrase conditional or negative: nothing runs early.
    static let hedges: Set<String> = [
        "не", "ни", "без", "если", "когда", "пока", "кроме", "вместо", "или", "может", "наверное", "чтобы", "либо",
    ]
    /// Browser ops that look for a tab first: their search may run early, their effect may not.
    static let tabSearchOps: Set<String> = [
        "br.tab.goto", "br.tab.close", "br.tabs.close", "br.tabs.list", "br.window.close", "br.tab.duplicate",
        "br.tab.copy_url", "br.tab.nav", "br.tab.step",
    ]
    /// A plan from the fuzzy app matcher must be at least this sure to launch anything early.
    static let openConfidence = 0.9

    /// Local intent detection on one interim (or the final) transcript. `plan` is the router's result for the same
    /// text, already computed by the voice loop; the router is only called again for a correction or a leading clause.
    public static func intent(text: String, plan: ExecutionPlan?, router: CommandRouter, risk: RiskPolicy,
                              axTrusted: Bool) -> SpeculativeIntent {
        let text = SpeechTextProcessor.withoutAddress(text)
        // While someone is describing a shortcut, no part of the example is a request to act.
        if VoiceRoutines.isTeaching(text) || EverydaySpeech.explanationOnly(text) || plan?.routeName.hasPrefix(RoutineCompiler.idPrefix) == true {
            return .invalidate("routine")
        }
        if EverydaySpeech.nonAction(EverydaySpeech.clean(text)) { return .invalidate("non-action") }
        let effective: String
        var plan = plan
        switch SpeechTextProcessor.resolveSelfCorrection(text) {
        case .aborted: return .invalidate("abort")
        case .unchanged(let t): effective = t
        case .corrected(_, let t, _):
            effective = t
            plan = router.route(t)
        }
        if RiskTable.requestRefusal(effective) != nil || RiskTable.requestsPrivateWindow(effective) { return .invalidate("manual") }
        let tokens = FuzzyMatcher.normalize(effective).split(separator: " ").map(String.init)
        guard let last = tokens.last else { return .none }
        if hesitation.contains(last) { return .invalidate("hesitation «\(last)»") }
        if tokens.contains(where: hedges.contains) { return .invalidate("hedge") }
        // A ref («нажми @12») points into the snapshot the user is looking at: a new read would renumber it.
        let mentionsRef = effective.contains("@") || effective.contains(where: \.isNumber)

        var steps: [SpeculativeKind] = []
        func add(_ k: SpeculativeKind) {
            if k.readsWindow && (!axTrusted || mentionsRef) { return }
            if !steps.contains(where: { $0.key == k.key }) { steps.append(k) }
        }

        if let plan {
            let classes = plan.steps.map { risk.classify($0.action) }
            if plan.declaredRisk == .forbidden || classes.contains(.forbidden) { return .invalidate("forbidden") }
            let needsYes = plan.declaredRisk == .requiresConfirmation || classes.contains(.requiresConfirmation)
            let sureApp = plan.routeName.hasPrefix("dialogue.") || plan.confidence >= openConfidence
            var refClick = false
            for step in plan.steps {
                switch step.action {
                case .openApp(let app):
                    // One unambiguous app per version; nothing that will need a «да» opens anything early.
                    if !needsYes, sureApp, !steps.contains(where: { if case .openApp = $0 { return true }; return false }) {
                        add(.openApp(app))
                    }
                case .captureWindowSnapshot:
                    add(.readWindow)
                case .clickElementByName(let q, let role):
                    add(.findElement(q, role: role))
                case .clickElementRef:
                    refClick = true
                case .op(let c):
                    if tabSearchOps.contains(c.name) {
                        let b = c.args["browser"] ?? ""
                        add(.listTabs(browser: b.isEmpty ? "auto" : b))
                    }
                    else if c.name == "ax.snapshot" { add(.readWindow) }
                    else if c.name == "ax.click_name", let n = c.args["name"], !n.isEmpty {
                        add(.findElement(n, role: (c.args["role"] ?? "").isEmpty ? nil : c.args["role"]))
                    } else if c.name == "ax.click_ref" { refClick = true }
                default:
                    break   // URLs, scripts, keys, files, messages: only after the speech ends
                }
            }
            if refClick { steps.removeAll(where: \.readsWindow) }
        } else {
            // The model will get this phrase. Its screen and its leading «открой X» can still be prepared locally.
            if ModelPrompt.isAboutScreen(effective) { add(.readWindow) }
            if let clause = leadingClause(effective), let p = router.route(clause), p.steps.count == 1,
               case .openApp(let app) = p.steps[0].action,
               p.routeName.hasPrefix("dialogue.") || p.confidence >= openConfidence,
               risk.classify(p.steps[0].action) == .reversible, p.declaredRisk != .requiresConfirmation, p.declaredRisk != .forbidden {
                add(.openApp(app))
            }
        }
        return steps.isEmpty ? .none : .steps(steps)
    }

    /// «открой Safari и найди рецепт» → «открой Safari».
    static func leadingClause(_ text: String) -> String? {
        let u = Utterance(text)
        let raw = text as NSString
        for i in u.words.indices.dropFirst() where i >= 2 && !u.words[i].quoted {
            let prev = u.words[i - 1], word = u.words[i]
            let gap = raw.substring(with: NSRange(location: prev.end, length: word.start - prev.end))
            if CommandLibrary.clauseJoiners.contains(word.token.norm) || gap.contains(",") {
                return u.rawSpan(0, i)
            }
        }
        return nil
    }
}

// MARK: - plan versions within one capture

/// The speculation state of one capture: plan versions (revisions), stability, and each step's phase:
/// planned (queued) → dispatched (handed to the engine) → finished (a record). A step refused or dropped before
/// it reached a hand goes back to nothing, so a later valid version may still run it.
struct SpeculationLedger {
    private(set) var revision = 0
    private(set) var key = ""
    private(set) var streak = 0
    private(set) var records: [SpeculativeRecord] = []
    private(set) var invalidations: [(at: ContinuousClock.Instant, reason: String, revision: Int)] = []
    private var lastText: String?
    private(set) var planned: [String: SpeculativeKind] = [:]
    private(set) var dispatched: [String: SpeculativeKind] = [:]

    /// At most this many speculative effects per phrase, and at most this many window reads (the laptop stays cool).
    static let maxSteps = 4
    static let maxWindowReads = 2

    mutating func reset() { self = SpeculationLedger() }

    private var taken: [SpeculativeKind] { Array(planned.values) + Array(dispatched.values) + records.map(\.kind) }
    private func known(_ k: String) -> Bool { planned[k] != nil || dispatched[k] != nil || records.contains { $0.kind.key == k } }

    private mutating func closeVersion(_ why: String, at now: ContinuousClock.Instant) {
        if !key.isEmpty || !records.isEmpty { invalidations.append((now, why, revision)) }
        revision += 1
        key = ""
        streak = 0
        planned = [:]                     // queued steps of the void version never start
    }

    /// Feeds one interim intent for `text`. Returns the steps to queue now (all tied to `revision`) and whether
    /// the current version was dropped. The same text again is no new evidence for anything but stability;
    /// new words that lost the target close the version (the streak starts over).
    mutating func observe(_ intent: SpeculativeIntent, text: String? = nil, incomplete: Bool, stableCount: Int,
                          now: ContinuousClock.Instant = .now) -> (start: [SpeculativeKind], invalidated: Bool) {
        let sameText = text != nil && text == lastText
        if let text { lastText = text }
        switch intent {
        case .none:
            guard !sameText, !key.isEmpty else { return ([], false) }
            closeVersion("lost target", at: now)
            return ([], true)
        case .invalidate(let why):
            closeVersion(why, at: now)
            return ([], true)
        case .steps(let kinds):
            let newKey = kinds.map(\.key).joined(separator: "|")
            var invalidated = false
            if newKey == key {
                streak += 1
            } else {
                if !key.isEmpty { closeVersion("revised", at: now); invalidated = true } else { revision += 1 }
                key = newKey
                streak = 1
            }
            var start: [SpeculativeKind] = []
            for k in kinds where !known(k.key) && taken.count < Self.maxSteps {
                if case .openApp = k {
                    // Launching waits for a stable, complete phrase; reading can start at once.
                    guard streak >= max(1, stableCount), !incomplete else { continue }
                }
                if k.readsWindow, taken.filter(\.readsWindow).count >= Self.maxWindowReads { continue }
                planned[k.key] = k
                start.append(k)
            }
            return (start, invalidated)
        }
    }

    /// The step leaves the queue for the engine.
    mutating func dispatch(_ k: SpeculativeKind) { planned[k.key] = nil; dispatched[k.key] = k }
    /// The engine refused it before any effect: as if it never was planned.
    mutating func refused(_ k: SpeculativeKind) { dispatched[k.key] = nil }
    mutating func finish(_ r: SpeculativeRecord) { dispatched[r.kind.key] = nil; records.append(r) }
    mutating func dropPlanned() { planned = [:] }

    func report() -> SpeculationReport {
        SpeculationReport(records: records, invalidations: invalidations.map { ($0.at, $0.reason) }, finalRevision: revision)
    }
}

// MARK: - what reaches the final command

/// Everything speculation did for one phrase, handed to `SkyDriveRuntime.run` with the final transcript.
public struct SpeculationReport: Sendable {
    public let records: [SpeculativeRecord]
    public let invalidations: [(at: ContinuousClock.Instant, reason: String)]
    public let finalRevision: Int

    public init(records: [SpeculativeRecord], invalidations: [(at: ContinuousClock.Instant, reason: String)] = [], finalRevision: Int = 0) {
        self.records = records
        self.invalidations = invalidations
        self.finalRevision = finalRevision
    }

    public var isEmpty: Bool { records.isEmpty && invalidations.isEmpty }

    /// Launches of apps that were not running before speculation started them.
    var launches: [SpeculativeRecord] {
        records.filter { r in
            if r.ok, r.launchedApp, case .openApp = r.kind { return true }
            return false
        }
    }

    /// The freshest staged window read among `candidates` young enough to adopt. Whether it is still the window in
    /// front (process, window, title) is checked when it is adopted, not here.
    static func latestRead(in candidates: [SpeculativeRecord], maxAge: Duration = .seconds(5)) -> SpeculativeRecord? {
        candidates.last { r in r.ok && r.kind.readsWindow && r.stagedID != nil && r.finishedAt.duration(to: .now) <= maxAge }
    }

    /// Does the final plan use this app?
    static func plan(_ plan: ExecutionPlan?, needs app: AppEntry) -> Bool {
        guard let plan else { return false }
        let names = Set([app.bundleID, app.displayName, app.englishName, app.localizedName].map { $0.lowercased() })
        return plan.steps.contains { st in
            switch st.action {
            case .openApp(let a): return a.bundleID == app.bundleID
            case .openURL(_, let a): return a?.bundleID == app.bundleID
            case .op(let c): return c.args.values.contains { names.contains($0.lowercased()) }
            default: return false
            }
        }
    }

    /// The single data-only section the model gets: what already ran and what is in front now.
    func modelNote(valid: [SpeculativeRecord], frontApp: String?) -> String? {
        var lines: [String] = []
        for r in valid where r.ok {
            switch r.kind {
            case .openApp(let a):
                lines.append("- \(a.displayName): " + (r.launchedApp ? "launched in the background, not frontmost yet" : "already running"))
            case .listTabs:
                let body = (r.result?.reply ?? r.summary).split(separator: "\n").prefix(30).joined(separator: "\n  ")
                lines.append("- Browser tabs (read-only list):\n  \(body)")
            case .readWindow:
                if let s = r.snapshot { lines.append("- Read the front window: \(s.appName), \(s.elements.count) elements") }
            case .findElement(let q, _):
                lines.append("- Looked up «\(q)» on screen: \(r.summary)")
            }
        }
        if let frontApp, !frontApp.isEmpty { lines.append("- Front app now: \(frontApp)") }
        return lines.isEmpty ? nil : lines.joined(separator: "\n")
    }

    /// Speculative steps are marked at the moment they happened, so they sit before speech_end on the timeline.
    func mark(on session: TraceSession) {
        for r in records {
            let ms = LiveVoiceMarks.ms(r.startedAt, r.finishedAt)
            session.mark(.speculativeStep, at: r.startedAt,
                         detail: "rev=\(r.revision) \(r.kind.key) \(r.ok ? "ok" : "skipped") \(String(format: "%.1f", ms))ms \(r.summary)")
        }
        for i in invalidations { session.mark(.speculativeInvalidated, at: i.at, detail: i.reason) }
    }
}

import ApplicationServices
import CoreGraphics
import Foundation

/// A call into the operation catalog: the single vocabulary shared by library commands, memory and model tools.
public struct OpCall: Sendable, Equatable, Hashable, Codable {
    public var name: String
    public var args: [String: String]

    public init(_ name: String, _ args: [String: String] = [:]) {
        self.name = name
        self.args = args
    }

    public subscript(key: String) -> String? { args[key] }

    public var summary: String {
        let a = args.keys.sorted().map { "\($0)=\(args[$0] ?? "")" }.joined(separator: ", ")
        return a.isEmpty ? name : "\(name)(\(a))"
    }
}

/// The immutable targets of a review. These are kept inside this run, not written to disk or shown as IDs.
/// Not Sendable on its own: `elements` are AXUIElement references (Core Foundation objects the compiler cannot vouch for).
struct WindowActionReview: @unchecked Sendable, Equatable {
    let pid: pid_t
    let elements: [AXUIElement]
    let titles: [String]
    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.pid == rhs.pid && lhs.titles == rhs.titles && lhs.elements.count == rhs.elements.count &&
        zip(lhs.elements, rhs.elements).allSatisfy { CFEqual($0.0, $0.1) }
    }
}
enum ReviewedTargets: Sendable, Equatable {
    case tabs(String, [TabInfo])
    case windows(WindowActionReview)
}
/// What the user must say yes to.
public struct ConfirmationRequest: Sendable, Equatable {
    public var action: String
    public var recipient: String?
    public var detail: String?
    public var items: [String]
    var reviewedTargets: ReviewedTargets?

    public init(action: String, recipient: String? = nil, detail: String? = nil, items: [String] = []) {
        self.action = action
        self.recipient = recipient
        self.detail = detail
        self.items = items
    }

    public var oneLine: String {
        var s = action
        if let r = recipient, !r.isEmpty { s += " → \(r)" }
        return s
    }

    /// A list of tabs or windows the person can untick one by one before saying «да».
    public var selectable: Bool { reviewedTargets != nil && !items.isEmpty }

    /// The same request without the items at these positions (what the person unticked); nil when nothing is left.
    /// Positions of `items` and of the reviewed tabs/windows are the same, so both lose the same entries.
    func removing(_ excluded: Set<Int>) -> ConfirmationRequest? {
        guard !excluded.isEmpty else { return self }
        let keep = items.indices.filter { !excluded.contains($0) }
        guard !keep.isEmpty else { return nil }
        var out = self
        out.items = keep.map { items[$0] }
        switch reviewedTargets {
        case .tabs(let id, let tabs)? where tabs.count == items.count:
            out.reviewedTargets = .tabs(id, keep.map { tabs[$0] })
        case .windows(let r)? where r.elements.count == items.count && r.titles.count == items.count:
            out.reviewedTargets = .windows(WindowActionReview(pid: r.pid, elements: keep.map { r.elements[$0] }, titles: keep.map { r.titles[$0] }))
        default:
            return self           // the lists do not line up: nothing is filtered, everything stays as it was shown
        }
        return out
    }
}

/// The answer to a question: yes or no, and which listed items the person unticked.
public struct ConfirmationDecision: Sendable, Equatable {
    public var approved: Bool
    public var excluded: Set<Int>
    public init(approved: Bool, excluded: Set<Int> = []) {
        self.approved = approved
        self.excluded = excluded
    }
}

extension ExecContext {
    /// The tabs the person said «да» to, when each of them is still among `fresh`. A tab may have been unticked on the card,
    /// and one that appeared afterwards is never added.
    func confirmedTabs(bundleID: String, fresh: [TabInfo]) -> [TabInfo]? {
        guard confirmed, case .tabs(let id, let reviewed)? = reviewedTargets, id == bundleID, !reviewed.isEmpty,
              reviewed.allSatisfy({ fresh.contains($0) }) else { return nil }
        return reviewed
    }

    /// The same for windows of one app (compared as the system compares them).
    func confirmedWindows(pid: pid_t, fresh: [AXUIElement]) -> [AXUIElement]? {
        guard confirmed, case .windows(let review)? = reviewedTargets, review.pid == pid, !review.elements.isEmpty,
              review.elements.allSatisfy({ e in fresh.contains { CFEqual($0, e) } }) else { return nil }
        return review.elements
    }
}

public enum OpPreflight: Sendable, Equatable {
    case proceed
    case confirm(ConfirmationRequest)
    case refuse(String)
}

public protocol ConfirmationProvider: Sendable {
    /// Suspends until the user answers (voice «да»/«нет», Enter/Esc). Returning false declines the step.
    func confirm(_ request: ConfirmationRequest) async -> Bool
    /// The same, with the items the person unticked on a list. Providers that cannot untick return none.
    func decide(_ request: ConfirmationRequest) async -> ConfirmationDecision
}

public extension ConfirmationProvider {
    func decide(_ request: ConfirmationRequest) async -> ConfirmationDecision {
        ConfirmationDecision(approved: await confirm(request))
    }
}

/// Visual / UI feedback channel. Implementations must return immediately (fire-and-forget).
public protocol AgentEventSink: Sendable {
    func emit(_ event: AgentEvent)
}

public enum AgentPhase: String, Sendable, Equatable {
    case idle, listening, thinking, acting, awaitingConfirmation
}

public enum AgentEvent: Sendable, Equatable {
    case phase(AgentPhase)
    case stepStarted(index: Int, total: Int, caption: String, target: CGPoint?)
    case stepFinished(index: Int, ok: Bool, target: CGRect?)
    case caption(String)
    case confirmation(ConfirmationRequest)
    case reply(String)
    /// The answer as far as the model has written it (the card shows it growing; `reply` follows with the whole text).
    case replyStreaming(String)
    case planPreview([String])
    case stopped
    /// The overlay steps aside (true) and comes back (false): a screenshot must not contain the agent's own cursor.
    case overlaySuspended(Bool)
    /// A step cannot go on without a macOS permission: the card says which one and where to switch it on.
    case permissionNeeded(title: String, reason: String)
    /// The model has not answered for a while (true) or has started answering again (false).
    case connection(slow: Bool)
    /// A note pinned next to `near` (global screen rect, origin top-left), or at the top of the screen.
    case sticker(text: String, near: CGRect?)
    case stickersCleared
    /// A ring, a box or an arrow drawn over the screen for a few seconds, to show the user something.
    case annotation(Annotation)
    /// The last reversible command can be taken back (its title, for «↩ Отменить»), or nothing can (nil).
    case undoAvailable(String?)
}

/// Per-run switches. Tests use them to confine browser operations to a test window / backend.
public struct RunOptions: Sendable {
    public var dryRun: Bool = false
    /// «Выполнять без подтверждений»: every question the engine would ask is answered «да» by itself and only written to the
    /// trace. What is forbidden stays forbidden, and password windows stay closed; those are not questions.
    public var autoApprove: Bool = false
    public var browserScope: BrowserScope = BrowserScope()
    public var chromiumBackend: (any ChromiumBackend)?
    /// Where screenshots and created files go when set (tests); nil ⇒ the user's usual folders.
    public var outputDirectory: URL?
    /// Folders searched for «найди файл …» (tests point this at their sandbox); nil ⇒ the home folder.
    public var searchRoots: [URL]?
    public init() {}
}

public struct HandSet: Sendable {
    public let url: URLWorkspaceHand
    public let script: ScriptHand
    public let ax: AccessibilityHand
    public init(url: URLWorkspaceHand, script: ScriptHand, ax: AccessibilityHand) {
        self.url = url
        self.script = script
        self.ax = ax
    }
}

public struct ExecContext: Sendable {
    public var catalog: AppCatalog
    public var hands: HandSet
    public var options: RunOptions
    public var events: (any AgentEventSink)?
    public var onFirstAction: (@Sendable () -> Void)?
    public var tables: LibraryTables
    /// True when the user already said «да» to this very step.
    var reviewedTargets: ReviewedTargets?
    public var confirmed: Bool = false

    public init(catalog: AppCatalog, hands: HandSet, options: RunOptions = RunOptions(), events: (any AgentEventSink)? = nil, onFirstAction: (@Sendable () -> Void)? = nil, tables: LibraryTables = .empty) {
        self.tables = tables
        self.catalog = catalog
        self.hands = hands
        self.options = options
        self.events = events
        self.onFirstAction = onFirstAction
    }

    public func markFirst() { onFirstAction?() }
}

public protocol OperationHandler: Sendable {
    var ops: [String] { get }
    func tier(of op: OpCall) -> HandTier
    /// Cheap check before the step runs: dynamic confirmation (e.g. several tabs), refusals.
    func preflight(_ op: OpCall, context: ExecContext) async throws -> OpPreflight
    func perform(_ op: OpCall, context: ExecContext) async throws -> HandActionResult
}

public extension OperationHandler {
    func preflight(_ op: OpCall, context: ExecContext) async throws -> OpPreflight { .proceed }
}

public final class OpRegistry: Sendable {
    private let table: [String: any OperationHandler]

    public init(handlers: [any OperationHandler]) {
        var t: [String: any OperationHandler] = [:]
        for h in handlers { for op in h.ops { t[op] = h } }
        self.table = t
    }

    public var names: Set<String> { Set(table.keys) }

    public func handler(for op: String) -> (any OperationHandler)? { table[op] }

    public func tier(of call: OpCall) -> HandTier {
        table[call.name]?.tier(of: call) ?? .urlAndWorkspace
    }

    /// Ops handled directly by the engine / runtime rather than a hand.
    public static let engineOps: Set<String> = [
        "ax.snapshot", "ax.click_ref", "ax.click_name",
        "agent.stop", "agent.repeat", "agent.mode", "agent.help", "agent.ask", "agent.consent", "reply", "ax.click_find",
    ]

    public static let standard = OpRegistry(handlers: [
        AppOps(), AppMakeOps(), SystemOps(), LocalOps(), ClipboardOps(), FileOps(), ChromiumOps(), UIOps(), KeyOps(), PasteOps(), MediaOps(), PIMOps(), ScreenOps(), StickerOps(), PointerOps(),
        SelectionOps(), SystemContextOps(), SpotlightOps(), ScreenOCROps(),
    ])

    public static var allKnownOps: Set<String> { standard.names.union(engineOps).union(["app.open", "app.hide", "url.open"]) }
}

// MARK: - Shared helpers for handlers

enum OpArgs {
    static func int(_ op: OpCall, _ key: String, default d: Int? = nil) throws -> Int {
        if let s = op.args[key], let v = Int(s.trimmingCharacters(in: .whitespaces)) { return v }
        if let d { return d }
        throw HandError.actionFailed("нет числового аргумента «\(key)» у \(op.name)")
    }

    static func string(_ op: OpCall, _ key: String) throws -> String {
        if let s = op.args[key], !s.isEmpty { return s }
        throw HandError.actionFailed("нет аргумента «\(key)» у \(op.name)")
    }

    static func expandHome(_ path: String) -> String {
        if path == "~" { return FileManager.default.homeDirectoryForCurrentUser.path }
        if path.hasPrefix("~/") { return FileManager.default.homeDirectoryForCurrentUser.path + String(path.dropFirst(1)) }
        return path
    }
}

func quoteAS(_ s: String) -> String {
    "\"" + s.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"") + "\""
}

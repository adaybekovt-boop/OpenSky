import Foundation

/// Transient metadata from the same AX read as the numbered elements. URLs are
/// comparisons for the engine, never additional context for a provider or trace.
struct BrowserObservation: Sendable, Equatable {
    var document: String?
    var videos: [Int: String] = [:]
    /// Accessibility child order in the document, independent of the breadth-first ref table.
    var videoOrder: [Int] = []
    var links: [Int: String] = [:]
    var browserControls: Set<Int> = []
    var webContent: Set<Int> = []
    var promoted: Set<Int> = []
    var embedded: Set<Int> = []
    var playerAd = false
    var videoPageLoaded: Bool?
    var playerPosition: Double?

    func onPage(_ element: SnapshotElement) -> Bool {
        webContent.contains(element.ref) && !browserControls.contains(element.ref) &&
        !embedded.contains(element.ref) && !promoted.contains(element.ref) &&
        element.states.allSatisfy { !["disabled", "недоступно"].contains($0) }
    }
}

/// A pause button can appear while the initial frame is buffering. Seekable
/// video must move forward. Live streams without a timeline need stable controls.
struct PlayerTimeline {
    private var began: Duration?
    private var previous: Double?
    mutating func advanced(position: Double?, at elapsed: Duration) -> Bool {
        if began == nil { began = elapsed }
        if let position {
            guard position.isFinite, position >= 0 else { return false }
            defer { previous = position }
            guard let previous else { return false }
            return position > previous
        }
        guard let began, previous == nil else { return false }
        return elapsed - began >= .milliseconds(1200)
    }
}

/// YouTube can publish watch links before it handles AXPress. Wait for the
/// requested result to survive a second read of the same page, then press once.
struct VideoResultReadiness {
    private var candidate: (id: String, document: String, since: Duration)?

    mutating func ready(id: String?, page: BrowserObservation?, at time: Duration) -> Bool {
        guard let id, let document = page?.document else { candidate = nil; return false }
        guard let last = candidate, last.id == id, last.document == document else {
            candidate = (id, document, time)
            return false
        }
        guard page?.videoPageLoaded != false else { return false }
        // Some browsers omit AXLoaded. Give the page a little longer in that case.
        return time - last.since >= .milliseconds(page?.videoPageLoaded == true ? 300 : 650)
    }
}

protocol BrowserObservationSource: WindowSnapshotEngine {
    func browserObservation() -> BrowserObservation?
}

struct PlaybackTarget: Sendable, Equatable {
    let ref: Int
    let id: String
    let ordinal: Int
    let observation: ObservedWindow
    let expiresAt: ContinuousClock.Instant

    /// A request to play this result includes a player check. A bare
    /// accessibility press cannot implement this operation by itself.
    func step(id: String = UUID().uuidString, after: [String] = []) -> PlanStep {
        var step = PlanStep(id: id, action: .op(OpCall("ax.play_result")), dependsOn: after,
                            description: "Включаю ролик №\(ordinal)")
        step.observation = observation
        step.playbackTarget = self
        return step
    }

    func isPlaying(_ snapshot: WindowSnapshot, page: BrowserObservation?, current: ObservedWindow?) -> Bool {
        guard let page, !page.playerAd, let document = page.document, PlaybackGoal.videoID(document) == id,
              current?.bundle == observation.bundle, current?.pid == observation.pid,
              current?.identity?.window == observation.identity?.window else { return false }
        return snapshot.elements.contains { element in
            let label = element.title.lowercased().trimmingCharacters(in: .whitespaces)
            return element.axRole == "AXButton" && page.onPage(element) &&
                ["пауза", "пауза (k)", "pause", "pause (k)"].contains(label)
        }
    }
}

struct PlaybackResults: Sendable {
    let goal: PlaybackGoal
    let items: [PlaybackTarget]

    init?(goal: PlaybackGoal, snapshot: WindowSnapshot, page: BrowserObservation?, stamp: ObservedWindow?,
          observedAt: ContinuousClock.Instant = .now) {
        guard let stamp, let page, let raw = page.document, goal.matches(raw),
              goal.app == nil || goal.app?.bundleID == snapshot.bundleID else { return nil }
        var seen = Set<String>()
        var valid: [PlaybackTarget] = []
        let links = snapshot.elements.filter { $0.axRole == "AXLink" }
        let order = page.videoOrder.isEmpty ? links.map(\.ref) : page.videoOrder
        for ref in order {
            guard let id = page.videos[ref], let element = links.first(where: { $0.ref == ref }),
                  page.onPage(element), !element.title.isEmpty, seen.insert(id).inserted else { continue }
            valid.append(PlaybackTarget(ref: element.ref, id: id, ordinal: valid.count + 1, observation: stamp,
                                        expiresAt: observedAt.advanced(by: .seconds(30))))
            if valid.count == 10 { break }
        }
        guard valid.count >= goal.ordinal else { return nil }
        self.goal = goal
        items = valid
    }

    func pick(_ ordinal: Int) -> PlaybackTarget? {
        guard ordinal > 0, ordinal <= items.count else { return nil }
        let item = items[ordinal - 1]
        return item.expiresAt > .now ? item : nil
    }
}

/// A fresh read of the active document. This deliberately asks for no page text
/// and does not replace a model's numbered snapshot.
protocol ActiveDocumentProviding: WindowSnapshotEngine {
    func activeDocument(pid: pid_t) -> String?
}

struct ElementEffect: Sendable {
    let control: SnapshotElement
    let window: ObservedWindow
    let title: String
    private let videoID: String?
    private let destination: String?

    init(control: SnapshotElement, window: ObservedWindow, title: String, page: BrowserObservation?) {
        self.control = control
        self.window = window
        self.title = title
        videoID = page?.videos[control.ref]
        destination = page?.links[control.ref]
    }

    var mayCorrectLink: Bool {
        control.axRole == "AXLink" && RiskTable.clickRequest(label: control.title) == nil
    }

    func confirmed(in snapshot: WindowSnapshot, current: ObservedWindow?, page now: BrowserObservation?, focus: Bool = false) -> Bool {
        guard let current, current.pid == window.pid, snapshot.bundleID == window.bundle,
              current.identity?.window == window.identity?.window else { return false }
        let same = snapshot.elements.first { $0.ref == control.ref && $0.axRole == control.axRole && $0.title == control.title }
        if focus { return same?.states.contains("фокус") == true }
        guard RiskTable.clickRequest(label: control.title, axRole: control.axRole) == nil else { return false }
        if let id = videoID {
            return now?.document.flatMap(PlaybackGoal.videoID) == id && now?.playerAd == false
        }
        if let address = destination {
            return now?.document.map { TabDestination.matches($0, requested: address) } == true
        }
        if let same {
            let before = Set(control.states).subtracting(["фокус"])
            let after = Set(same.states).subtracting(["фокус"])
            if before != after && !after.isDisjoint(with: ["вкл", "выкл", "выбрана", "отмечено"]) { return true }
            if ["AXTextArea", "AXTextField", "AXSearchField"].contains(control.axRole) {
                return same.states.contains("фокус")
            }
        }
        // Focus, an unrelated notification or a different counter do not verify navigation.
        if !control.title.isEmpty, snapshot.windowTitle != title,
           snapshot.windowTitle.localizedCaseInsensitiveContains(control.title) { return true }
        if same == nil, !snapshot.truncated, !snapshot.elements.contains(where: { $0.title == control.title }) {
            return snapshot.windowTitle != title
                || RiskTable.clearingWords.contains { RiskTable.clearsOnly($0, RiskTable.words(control.title)) }
        }
        return false
    }
}

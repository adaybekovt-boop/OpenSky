import Foundation

/// Transient metadata from the same AX read as the numbered elements. URLs are
/// comparisons for the engine, never additional context for a provider or trace.
struct BrowserObservation: Sendable {
    var document: String?
    var videos: [Int: String] = [:]
    var promoted: Set<Int> = []
    var playerAd = false
}

protocol BrowserObservationSource: WindowSnapshotEngine {
    func browserObservation() -> BrowserObservation?
}

struct PlaybackTarget: Sendable, Equatable {
    let ref: Int
    let id: String
    let ordinal: Int
    let observation: ObservedWindow

    func isPlaying(_ snapshot: WindowSnapshot, page: BrowserObservation?, current: ObservedWindow?) -> Bool {
        guard let page, !page.playerAd, let document = page.document, PlaybackGoal.videoID(document) == id,
              current?.bundle == observation.bundle, current?.pid == observation.pid,
              current?.identity?.window == observation.identity?.window else { return false }
        return snapshot.elements.contains { element in
            let label = element.title.lowercased().trimmingCharacters(in: .whitespaces)
            return element.axRole == "AXButton" && !element.states.contains("disabled") &&
                ["пауза", "пауза (k)", "pause", "pause (k)"].contains(label)
        }
    }
}

struct PlaybackResults: Sendable {
    let observedAt = ContinuousClock.now
    let items: [PlaybackTarget]

    init?(goal: PlaybackGoal, snapshot: WindowSnapshot, page: BrowserObservation?, stamp: ObservedWindow?) {
        guard let stamp, let page, let raw = page.document, goal.matches(raw),
              goal.app == nil || goal.app?.bundleID == snapshot.bundleID else { return nil }
        var seen = Set<String>()
        var valid: [PlaybackTarget] = []
        for element in snapshot.elements where element.axRole == "AXLink" {
            guard let id = page.videos[element.ref], !page.promoted.contains(element.ref), !element.title.isEmpty,
                  !element.states.contains("disabled"), seen.insert(id).inserted else { continue }
            valid.append(PlaybackTarget(ref: element.ref, id: id, ordinal: valid.count + 1, observation: stamp))
            if valid.count == 10 { break }
        }
        guard valid.count >= goal.ordinal else { return nil }
        items = valid
    }

    func pick(_ ordinal: Int) -> PlaybackTarget? {
        guard observedAt.duration(to: .now) < .seconds(30), ordinal > 0, ordinal <= items.count else { return nil }
        return items[ordinal - 1]
    }
}

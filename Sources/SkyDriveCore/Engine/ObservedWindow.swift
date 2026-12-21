import Foundation

/// Ephemeral identity only. The AX implementation keeps handles, URLs and text on the
/// device and exposes opaque comparisons. Neither a snapshot nor an AX handle enters a plan.
struct AXWindowIdentity: Equatable, Sendable {
    let window: UUID
    let revision: UUID
}

protocol AXIdentityProviding: WindowSnapshotEngine {
    func currentIdentity() -> AXWindowIdentity?
}

struct ObservedWindow: Sendable, Equatable {
    let pid: pid_t?
    let bundle: String?
    let identity: AXWindowIdentity?
    let fingerprint: Int
    let limit: Int

    init(_ snapshot: WindowSnapshot, engine: any WindowSnapshotEngine, front: FrontApp?) {
        pid = front?.pid
        bundle = snapshot.bundleID
        identity = (engine as? any AXIdentityProviding)?.currentIdentity()
        limit = snapshot.truncated ? min(300, max(1, snapshot.elements.count)) : 300
        var h = Hasher()
        h.combine(snapshot.appName)
        h.combine(snapshot.windowTitle)
        for e in snapshot.elements {
            h.combine(e.ref)
            h.combine(e.axRole)
            h.combine(e.title)
            h.combine(e.states)
        }
        if let page = (engine as? any BrowserObservationSource)?.browserObservation() {
            h.combine(page.document)
            h.combine(page.videos)
            h.combine(page.videoOrder)
            h.combine(page.embedded)
            h.combine(page.links)
            h.combine(page.playerAd)
            h.combine(page.browserControls)
            h.combine(page.webContent)
            h.combine(page.promoted)
        }
        fingerprint = h.finalize()
    }

    static let changed = "Окно или элемент изменились. Обнови выбор."
}

/// The local identity is paired with the text at read time. Only the text
/// goes to the provider. A later ref table cannot lend its identity to it.
struct ModelWindow: Sendable {
    let text: String
    let observation: ObservedWindow?
    var adopted = false
}

extension StepAction {
    var elementReference: Int? {
        switch self {
        case .clickElementRef(let ref): return ref
        case .op(let call) where call.name == "ax.click_ref": return Int(call["ref"] ?? "")
        default: return nil
        }
    }

    var isElementAction: Bool {
        switch self {
        case .clickElementRef, .clickElementByName: return true
        case .op(let call): return ["ax.click_ref", "ax.click_name", "ax.click_find", "ax.play_result"].contains(call.name)
        default: return false
        }
    }
}

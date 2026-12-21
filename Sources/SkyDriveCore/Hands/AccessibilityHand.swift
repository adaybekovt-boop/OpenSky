import Foundation

/// Tier 3 facade wrapping any `WindowSnapshotEngine` (SwiftAX now, Rust engine later).
public final class AccessibilityHand: Sendable {
    public let snapshotEngine: any WindowSnapshotEngine

    public init(snapshotEngine: any WindowSnapshotEngine = SwiftAXSnapshotEngine()) {
        self.snapshotEngine = snapshotEngine
    }

    /// Title of element `ref` in the latest snapshot, if there is one.
    public func elementTitle(ref: Int) -> String? {
        snapshotEngine.latestSnapshot()?.elements.first { $0.ref == ref }?.title
    }

    /// Element `ref` of the latest snapshot: its title and its role, read together.
    public func element(ref: Int) -> SnapshotElement? {
        snapshotEngine.latestSnapshot()?.elements.first { $0.ref == ref }
    }

    /// On-screen frame of element `ref` in the latest snapshot (global coordinates, origin top-left).
    public func elementFrame(ref: Int) -> CGRect? {
        snapshotEngine.latestSnapshot()?.elements.first { $0.ref == ref }?.frame
    }

    public func isTrusted() -> Bool {
        snapshotEngine.isAccessibilityTrusted()
    }

    public func captureActiveWindow(
        maxElements: Int = 300,
        onFirstAction: (@Sendable () -> Void)? = nil
    ) throws -> HandActionResult {
        try Task.checkCancellation()
        onFirstAction?()
        let snap = try snapshotEngine.captureActiveWindow(maxElements: maxElements)
        let truncNote = snap.truncated ? " (обрезано до \(maxElements))" : ""
        let flagNote = snap.enhancedFlagToggled.map { ", flag=\($0)" } ?? ""
        let summary = "Снимок \(snap.appName): \(snap.elements.count) элем. за \(String(format: "%.1f", snap.durationMs)) мс\(truncNote)"
        return HandActionResult(
            tier: .accessibility,
            summary: summary,
            visibleConfirmed: true,
            detail: "engine=\(snap.engineName) visited=\(snap.visitedNodeCount)\(flagNote)",
            snapshot: snap
        )
    }

    public func captureApplication(
        pid: pid_t,
        appName: String,
        bundleID: String?,
        maxElements: Int = 300,
        onFirstAction: (@Sendable () -> Void)? = nil
    ) throws -> HandActionResult {
        try Task.checkCancellation()
        onFirstAction?()
        let snap = try snapshotEngine.captureApplication(
            pid: pid,
            appName: appName,
            bundleID: bundleID,
            maxElements: maxElements
        )
        let summary = "Снимок \(snap.appName): \(snap.elements.count) элем. за \(String(format: "%.1f", snap.durationMs)) мс"
        return HandActionResult(
            tier: .accessibility,
            summary: summary,
            visibleConfirmed: true,
            detail: "engine=\(snap.engineName) visited=\(snap.visitedNodeCount)",
            snapshot: snap
        )
    }

    public func click(
        ref: Int,
        onFirstAction: (@Sendable () -> Void)? = nil
    ) throws -> HandActionResult {
        try act(ref: ref, expected: nil, onFirstAction: onFirstAction)
    }

    public func focus(ref: Int, onFirstAction: (@Sendable () -> Void)? = nil) throws -> HandActionResult {
        try act(ref: ref, expected: nil, focus: true, onFirstAction: onFirstAction)
    }

    /// Bind the reviewed revision through the last callback and native action
    /// lookup. A replacement ref table cannot retarget an already reviewed press.
    func act(ref: Int, expected: AXWindowIdentity?, focus: Bool = false, onFirstAction: (@Sendable () -> Void)?,
             revalidate: () throws -> Void = {}) throws -> HandActionResult {
        try Task.checkCancellation()
        onFirstAction?()
        let frame = elementFrame(ref: ref)
        let info: ClickedElementInfo
        if let native = snapshotEngine as? SwiftAXSnapshotEngine {
            info = try native.act(ref: ref, expected: expected, focus: focus, revalidate: revalidate)
        } else {
            try revalidate()
            if let expected, (snapshotEngine as? any AXIdentityProviding)?.currentIdentity() != expected {
                throw HandError.actionFailed(ObservedWindow.changed)
            }
            try Task.checkCancellation()
            info = try focus ? snapshotEngine.focus(ref: ref) : snapshotEngine.click(ref: ref)
        }
        let summary = focus ? "Поле @\(info.ref) «\(info.title)»"
            : "Нажато @\(info.ref) \(info.russianRole) «\(info.title)» (\(String(format: "%.2f", info.durationMs)) мс)"
        return HandActionResult(tier: .accessibility, summary: summary, visibleConfirmed: true,
                                detail: "action=\(info.actionUsed)", target: frame)
    }

    public func clickByName(
        _ query: String,
        preferredRole: String? = nil,
        onFirstAction: (@Sendable () -> Void)? = nil
    ) throws -> HandActionResult {
        try Task.checkCancellation()
        onFirstAction?()
        let info = try snapshotEngine.clickByName(query, preferredRole: preferredRole)
        return HandActionResult(
            tier: .accessibility,
            summary: "Нажато @\(info.ref) \(info.russianRole) «\(info.title)» (\(String(format: "%.2f", info.durationMs)) мс)",
            visibleConfirmed: true,
            detail: "action=\(info.actionUsed)",
            target: elementFrame(ref: info.ref)
        )
    }
}

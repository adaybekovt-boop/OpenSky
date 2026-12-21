import AppKit
import QuartzCore
import SkyDriveCore

/// What the agent draws to show the user something: a ring or a box round a thing, an arrow to it, with a short label.
/// Each drawing is a click-through panel over its area; it fades after a few seconds and never gets into the agent's screenshots.
@MainActor
final class AnnotationBoard {
    private var panels: [NSPanel] = []
    static let lifetime: TimeInterval = 7
    static let maxCount = 4
    private let tint = NSColor(red: 1.0, green: 0.32, blue: 0.36, alpha: 1)

    func show(_ a: Annotation) {
        if panels.count >= Self.maxCount { remove(panels[0]) }
        guard let primary = NSScreen.screens.first else { return }
        // Global points (top-left origin) → Cocoa (bottom-left), with room round the shape for the stroke, the head and the label.
        func cocoa(_ p: CGPoint) -> CGPoint { CGPoint(x: p.x, y: primary.frame.height - p.y) }
        let from = cocoa(a.from), to = cocoa(a.to)
        var area = CGRect(x: min(from.x, to.x), y: min(from.y, to.y), width: abs(to.x - from.x), height: abs(to.y - from.y)).insetBy(dx: -40, dy: -40)
        if a.label != nil { area = area.union(CGRect(x: area.minX, y: area.minY - 30, width: max(area.width, 220), height: 30)) }

        let p = NSPanel(contentRect: area, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        p.isOpaque = false
        p.backgroundColor = .clear
        p.hasShadow = false
        p.level = .statusBar
        p.ignoresMouseEvents = true
        p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        p.isReleasedWhenClosed = false
        let view = NSView(frame: NSRect(origin: .zero, size: area.size))
        view.wantsLayer = true
        p.contentView = view
        RecordingVisibility.register(p)

        let local = { (q: CGPoint) in CGPoint(x: q.x - area.minX, y: q.y - area.minY) }
        let shape = CAShapeLayer()
        shape.strokeColor = tint.cgColor
        shape.fillColor = nil
        shape.lineWidth = 4
        shape.lineCap = .round
        shape.lineJoin = .round
        shape.shadowColor = NSColor.black.cgColor
        shape.shadowOpacity = 0.35
        shape.shadowRadius = 3
        shape.shadowOffset = .zero
        let path = CGMutablePath()
        let a0 = local(from), a1 = local(to)
        switch a.kind {
        case .circle:
            path.addEllipse(in: CGRect(x: min(a0.x, a1.x), y: min(a0.y, a1.y), width: abs(a1.x - a0.x), height: abs(a1.y - a0.y)))
        case .box:
            path.addRoundedRect(in: CGRect(x: min(a0.x, a1.x), y: min(a0.y, a1.y), width: abs(a1.x - a0.x), height: abs(a1.y - a0.y)),
                                cornerWidth: 8, cornerHeight: 8)
        case .arrow:
            path.move(to: a0)
            path.addLine(to: a1)
            let angle = atan2(a1.y - a0.y, a1.x - a0.x)
            for side in [-1.0, 1.0] {
                let wing = angle + .pi - side * .pi / 7
                path.move(to: a1)
                path.addLine(to: CGPoint(x: a1.x + 18 * cos(wing), y: a1.y + 18 * sin(wing)))
            }
        }
        shape.path = path
        view.layer?.addSublayer(shape)

        if let label = a.label {
            let text = CATextLayer()
            text.string = label
            text.font = NSFont.systemFont(ofSize: 14, weight: .semibold)
            text.fontSize = 14
            text.foregroundColor = NSColor.white.cgColor
            text.backgroundColor = tint.cgColor
            text.cornerRadius = 7
            text.alignmentMode = .center
            text.contentsScale = NSScreen.main?.backingScaleFactor ?? 2
            let width = min(area.width, CGFloat(label.count) * 8.5 + 20)
            let anchor = a.kind == .arrow ? a0 : CGPoint(x: min(a0.x, a1.x), y: min(a0.y, a1.y))
            text.frame = CGRect(x: max(0, min(anchor.x - width / 2, area.width - width)), y: max(0, anchor.y - 28), width: width, height: 22)
            view.layer?.addSublayer(text)
        }

        // Drawn in, not just shown (unless the person asked for less motion).
        if !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            let draw = CABasicAnimation(keyPath: "strokeEnd")
            draw.fromValue = 0
            draw.toValue = 1
            draw.duration = 0.35
            shape.add(draw, forKey: "draw")
        }
        p.orderFrontRegardless()
        panels.append(p)
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.lifetime) { [weak self, weak p] in
            if let p { self?.remove(p) }
        }
    }

    func clear() { for p in panels { remove(p) } }

    /// Kept out of the agent's own screenshots, like the stickers.
    func setSuspended(_ on: Bool) { for p in panels { if on { p.orderOut(nil) } else { p.orderFrontRegardless() } } }

    private func remove(_ p: NSPanel) {
        panels.removeAll { $0 === p }
        NSAnimationContext.runAnimationGroup({ ctx in
            ctx.duration = 0.25
            p.animator().alphaValue = 0
        }, completionHandler: { MainActor.assumeIsolated { p.orderOut(nil) } })
    }
}

import AppKit
import SkyDriveCore

/// The one control that must always be reachable while the agent works: a small glass capsule «Стоп» at the bottom of the main display.
/// It never takes focus, so the app being driven keeps it.
@MainActor
final class StopPanel {
    var onStop: (@MainActor () -> Void)?
    private var panel: NSPanel?
    private var shown = false

    private func build() -> NSPanel {
        let size = NSSize(width: 104, height: 44)
        let p = NSPanel(contentRect: NSRect(origin: .zero, size: size), styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        p.isOpaque = false
        p.backgroundColor = .clear
        p.hasShadow = true
        p.level = NSWindow.Level(rawValue: NSWindow.Level.screenSaver.rawValue + 1)
        p.collectionBehavior = [.canJoinAllSpaces, .stationary, .fullScreenAuxiliary, .ignoresCycle]
        p.isReleasedWhenClosed = false
        p.hidesOnDeactivate = false
        RecordingVisibility.register(p)

        let button = StopButton(frame: NSRect(origin: .zero, size: size))
        button.setAccessibilityElement(true)
        button.setAccessibilityRole(.button)
        button.setAccessibilityLabel("Остановить выполнение")
        button.onPress = { [weak self] in self?.onStop?() }

        let content: NSView
        if #available(macOS 26.0, *) {
            let glass = NSGlassEffectView(frame: NSRect(origin: .zero, size: size))
            glass.cornerRadius = size.height / 2
            glass.contentView = button
            content = glass
        } else {
            let fx = NSVisualEffectView(frame: NSRect(origin: .zero, size: size))
            fx.material = .hudWindow
            fx.blendingMode = .behindWindow
            fx.state = .active
            fx.wantsLayer = true
            fx.layer?.cornerRadius = size.height / 2
            fx.layer?.masksToBounds = true
            fx.addSubview(button)
            content = fx
        }
        p.contentView = content
        return p
    }

    func show() {
        guard !shown else { return }
        shown = true
        let p = panel ?? build()
        panel = p
        reposition()
        p.alphaValue = 0
        p.orderFrontRegardless()
        NSAnimationContext.runAnimationGroup { $0.duration = 0.18; p.animator().alphaValue = 1 }
    }

    func reposition() {
        guard shown, let p = panel, let f = NotchLayout.screen?.visibleFrame else { return }
        p.setFrameOrigin(NSPoint(x: f.midX - p.frame.width / 2, y: f.minY + 24))
    }

    /// Out of the way while a screenshot is taken.
    func setSuspended(_ on: Bool) {
        guard let p = panel else { return }
        if on { p.orderOut(nil) } else if shown { p.orderFrontRegardless() }
    }

    func hide() {
        guard shown, let p = panel else { return }
        shown = false
        NSAnimationContext.runAnimationGroup({ $0.duration = 0.2; p.animator().alphaValue = 0 }, completionHandler: { [weak self] in
            MainActor.assumeIsolated { if self?.shown == false { p.orderOut(nil) } }
        })
    }
}

/// Capsule label «Стоп» with a small square, hover and press feedback.
final class StopButton: NSView {
    var onPress: (() -> Void)?
    private var hovered = false { didSet { needsDisplay = true } }
    private var pressed = false { didSet { needsDisplay = true } }
    private var tracking: NSTrackingArea?

    override func accessibilityPerformPress() -> Bool {
        guard let onPress else { return false }
        onPress()
        return true
    }
    override var acceptsFirstResponder: Bool { false }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override var mouseDownCanMoveWindow: Bool { false }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracking { removeTrackingArea(tracking) }
        let area = NSTrackingArea(rect: bounds, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self)
        addTrackingArea(area)
        tracking = area
    }

    override func mouseEntered(with event: NSEvent) { hovered = true }
    override func mouseExited(with event: NSEvent) { hovered = false; pressed = false }
    override func mouseDown(with event: NSEvent) { pressed = true }
    override func mouseUp(with event: NSEvent) {
        pressed = false
        if bounds.contains(convert(event.locationInWindow, from: nil)) { onPress?() }
    }

    override func draw(_ dirtyRect: NSRect) {
        let isDark = effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        if pressed || hovered {
            let tint = isDark ? NSColor.white : NSColor.black
            tint.withAlphaComponent(pressed ? 0.16 : 0.08).setFill()
            NSBezierPath(roundedRect: bounds, xRadius: bounds.height / 2, yRadius: bounds.height / 2).fill()
        }
        let text = NSAttributedString(string: "Стоп", attributes: [
            .font: NSFont.systemFont(ofSize: 13.5, weight: .semibold),
            .foregroundColor: NSColor.labelColor,
        ])
        let ts = text.size()
        let sq: CGFloat = 9, gap: CGFloat = 8
        let total = sq + gap + ts.width
        let x = (bounds.width - total) / 2
        let sqRect = NSRect(x: x, y: (bounds.height - sq) / 2, width: sq, height: sq)
        (isDark ? NSColor(srgbRed: 1.0, green: 0.27, blue: 0.23, alpha: 1) : NSColor(srgbRed: 1.0, green: 0.23, blue: 0.19, alpha: 1)).setFill()
        NSBezierPath(roundedRect: sqRect, xRadius: 2.5, yRadius: 2.5).fill()
        text.draw(at: NSPoint(x: x + sq + gap, y: (bounds.height - ts.height) / 2))
    }
}

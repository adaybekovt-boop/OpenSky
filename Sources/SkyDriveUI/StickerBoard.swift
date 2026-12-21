import AppKit
import SwiftUI

/// The agent's sticky notes: small tilted cards next to what they are about. They stay until the person closes one
/// with the × that shows on hover, or says «убери стикеры». Past twelve the oldest makes room.
@MainActor
final class StickerBoard {
    private var panels: [NSPanel] = []
    static let maxCount = 12
    static let width: CGFloat = 190
    /// The × sits in this corner (top right of the panel, in points).
    static let closeZone: CGFloat = 46
    /// When the last one was put up: the error line of a run whose answer is already pinned is not shown on top of it.
    private(set) var lastPlaced: Date = .distantPast

    /// `near` is a global AX rect (origin top-left of the primary screen); nil puts it under the island.
    func place(_ text: String, near: CGRect?) {
        if panels.count >= Self.maxCount { remove(panels[0], animated: false) }
        let tilt = [-3.0, 2.2, -1.6, 2.8][panels.count % 4]
        let hover = StickerHover()
        let host = NSHostingView(rootView: StickerView(text: text, tilt: tilt, hover: hover))
        let size = host.fittingSize
        let frame = Self.frame(for: size, near: near.flatMap(Self.cocoaRect), index: panels.count)

        let p = NSPanel(contentRect: frame, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        p.isOpaque = false
        p.backgroundColor = .clear
        p.hasShadow = false
        p.level = .floating
        p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        p.isReleasedWhenClosed = false
        p.hidesOnDeactivate = false
        host.frame = NSRect(origin: .zero, size: frame.size)
        let click = ClickCatcher(frame: host.frame)
        click.addSubview(host)
        click.onHover = { hover.on = $0 }
        click.onClose = { [weak self, weak p] in if let p { self?.remove(p, animated: true) } }
        p.contentView = click
        RecordingVisibility.register(p)

        // Lands like a sticker: slightly bigger and transparent, then settles.
        p.alphaValue = 0
        p.setFrame(frame.insetBy(dx: -8, dy: -8).offsetBy(dx: 0, dy: 6), display: false)
        p.orderFrontRegardless()
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion ? 0.12 : 0.32
            ctx.timingFunction = CAMediaTimingFunction(controlPoints: 0.2, 1.3, 0.4, 1.0)
            p.animator().alphaValue = 1
            p.animator().setFrame(frame, display: true)
        }
        panels.append(p)
        lastPlaced = Date()
        Sounds.director.sticker()
    }

    var count: Int { panels.count }

    func clear() { for p in panels { remove(p, animated: true) } }

    /// Screenshots of the agent's own never contain its notes.
    func setSuspended(_ on: Bool) { for p in panels { if on { p.orderOut(nil) } else { p.orderFrontRegardless() } } }

    private func remove(_ p: NSPanel, animated: Bool) {
        panels.removeAll { $0 === p }
        guard animated else { p.orderOut(nil); return }
        NSAnimationContext.runAnimationGroup({ ctx in
            ctx.duration = 0.18
            p.animator().alphaValue = 0
        }, completionHandler: { p.orderOut(nil) })
    }

    static func cocoaRect(_ ax: CGRect) -> CGRect? {
        guard let primary = NSScreen.screens.first else { return nil }
        return CGRect(x: ax.minX, y: primary.frame.height - ax.maxY, width: ax.width, height: ax.height)
    }

    /// Right of the target if it fits, else left, else below; always inside the screen's visible area.
    static func frame(for size: CGSize, near target: CGRect?, index: Int) -> NSRect {
        let screen = target.flatMap { t in NSScreen.screens.first { $0.frame.intersects(t) } } ?? NSScreen.main ?? NSScreen.screens.first
        let area = screen?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        var origin: CGPoint
        if let t = target {
            let gap: CGFloat = 10
            if t.maxX + gap + size.width <= area.maxX {
                origin = CGPoint(x: t.maxX + gap, y: t.midY - size.height / 2)
            } else if t.minX - gap - size.width >= area.minX {
                origin = CGPoint(x: t.minX - gap - size.width, y: t.midY - size.height / 2)
            } else {
                origin = CGPoint(x: t.midX - size.width / 2, y: t.minY - gap - size.height)
            }
        } else {
            // Under the island, fanned out so several do not cover each other.
            origin = CGPoint(x: area.midX - size.width / 2 + CGFloat(index) * 36, y: area.maxY - 90 - size.height - CGFloat(index) * 18)
        }
        origin.x = min(max(origin.x, area.minX + 6), area.maxX - size.width - 6)
        origin.y = min(max(origin.y, area.minY + 6), area.maxY - size.height - 6)
        return NSRect(origin: origin, size: size)
    }
}

/// Whether the pointer is over the sticker: the × shows only then.
@MainActor
final class StickerHover: ObservableObject {
    @Published var on = false
}

/// Hover shows the ×; only a click on the × closes the note, so a stray click on it loses nothing.
private final class ClickCatcher: NSView {
    var onHover: ((Bool) -> Void)?
    var onClose: (() -> Void)?
    private var area: NSTrackingArea?

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let area { removeTrackingArea(area) }
        let a = NSTrackingArea(rect: bounds, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self)
        addTrackingArea(a)
        area = a
    }
    override func mouseEntered(with event: NSEvent) { onHover?(true) }
    override func mouseExited(with event: NSEvent) { onHover?(false) }
    override func mouseUp(with event: NSEvent) {
        let p = convert(event.locationInWindow, from: nil)
        if p.x >= bounds.width - StickerBoard.closeZone, p.y >= bounds.height - StickerBoard.closeZone { onClose?() }
    }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

struct StickerView: View {
    let text: String
    let tilt: Double
    @ObservedObject var hover: StickerHover

    var body: some View {
        Text(text)
            .font(.system(size: 12.5, weight: .semibold, design: .rounded))
            .foregroundStyle(Color(red: 0.23, green: 0.18, blue: 0.05))
            .multilineTextAlignment(.leading)
            .lineSpacing(1.5)
            .fixedSize(horizontal: false, vertical: true)
            .frame(width: StickerBoard.width - 28, alignment: .leading)
            .padding(.horizontal, 14)
            .padding(.top, 16)
            .padding(.bottom, 13)
            .background(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(LinearGradient(colors: [Color(red: 1.0, green: 0.93, blue: 0.56), Color(red: 1.0, green: 0.86, blue: 0.40)],
                                         startPoint: .top, endPoint: .bottom))
                    .shadow(color: .black.opacity(0.22), radius: 9, x: 0, y: 5)
            )
            .overlay(alignment: .top) {
                // A strip of tape holding it.
                RoundedRectangle(cornerRadius: 2)
                    .fill(Color.white.opacity(0.55))
                    .frame(width: 46, height: 12)
                    .rotationEffect(.degrees(-tilt * 1.5))
                    .offset(y: -5)
            }
            .overlay(alignment: .topTrailing) {
                Image(systemName: "xmark")
                    .font(.system(size: 9, weight: .bold))
                    .foregroundStyle(.white)
                    .frame(width: 20, height: 20)
                    .background(Circle().fill(Color.black.opacity(0.62)))
                    .offset(x: 7, y: -7)
                    .opacity(hover.on ? 1 : 0)
                    .animation(.easeOut(duration: 0.12), value: hover.on)
                    .accessibilityLabel("Убрать стикер")
            }
            .rotationEffect(.degrees(tilt))
            .padding(18)
            .accessibilityLabel("Стикер: \(text)")
    }
}

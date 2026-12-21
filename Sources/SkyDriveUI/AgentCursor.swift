import AppKit
import QuartzCore
import ImageIO
import SkyDriveCore

/// The agent's cursor uses the app's own mark with a vector fallback. The animations run in the
/// render server, so the main thread does nothing while the cursor rests or flies.
@MainActor
public final class AgentCursor {
    // Geometry (points). The pointer's tip is the hot spot; everything is laid out in a 28×28 box, tip at 3,3 from the top-left.
    static let box = CGSize(width: 28, height: 28)
    static let tip = CGPoint(x: 3, y: 3)
    static let centroid = CGPoint(x: 11, y: 11)

    /// Moves with the flight; the caption rides along.
    public let holder = CALayer()
    /// Everything that squeezes on a click.
    private let visuals = CALayer()
    private let glow = CAGradientLayer()
    private let thinkingArc = CAShapeLayer()
    private let ring = CAShapeLayer()
    private let body = CALayer()
    private let glyph = CAShapeLayer()
    private let captionBox = CALayer()
    private let captionSheen = CAGradientLayer()
    private let captionText = CATextLayer()

    static let accent = NSColor(srgbRed: 0.07, green: 0.40, blue: 0.88, alpha: 1)
    static let accentSoft = NSColor(srgbRed: 0.25, green: 0.59, blue: 1.0, alpha: 1)
    private var reduced: Bool { NSWorkspace.shared.accessibilityDisplayShouldReduceMotion }

    /// Renderers run outside the app bundle: they point here at Resources/LogoMark.png before the first cursor is made.
    public static var markFile: URL?

    // A single small texture shared by all monitors. The tip is the anchor,
    // so breathing and banking do not displace the destination of a click.
    private static let mascot: CGImage? = {
        guard let url = Bundle.main.url(forResource: "LogoMark", withExtension: "png") ?? markFile,
              let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
        return CGImageSourceCreateThumbnailAtIndex(source, 0, [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceThumbnailMaxPixelSize: 96,
            kCGImageSourceShouldCacheImmediately: true
        ] as CFDictionary)
    }()

    public init() {
        let box = Self.box
        let anchor = CGPoint(x: Self.tip.x / box.width, y: (box.height - Self.tip.y) / box.height)
        func place(_ l: CALayer) {
            l.bounds = CGRect(origin: .zero, size: box)
            l.anchorPoint = anchor
            l.position = CGPoint(x: anchor.x * box.width, y: anchor.y * box.height)
        }
        holder.bounds = CGRect(origin: .zero, size: box)
        holder.anchorPoint = anchor
        place(visuals)
        place(body)
        holder.addSublayer(visuals)

        let c = Self.yUp(Self.centroid)

        // glow
        glow.bounds = CGRect(x: 0, y: 0, width: 44, height: 44)
        glow.position = c
        glow.type = .radial
        glow.colors = [Self.accent.withAlphaComponent(0.20).cgColor, Self.accentSoft.withAlphaComponent(0.14).cgColor, Self.accent.withAlphaComponent(0).cgColor]
        glow.locations = [0, 0.45, 1]
        glow.startPoint = CGPoint(x: 0.5, y: 0.5)
        glow.endPoint = CGPoint(x: 1, y: 1)
        visuals.addSublayer(glow)

        // thinking arc (hidden until the model is thinking)
        thinkingArc.bounds = CGRect(x: 0, y: 0, width: 52, height: 52)
        thinkingArc.position = c
        thinkingArc.path = CGPath(ellipseIn: CGRect(x: 6, y: 6, width: 40, height: 40), transform: nil)
        thinkingArc.fillColor = nil
        thinkingArc.strokeColor = NSColor(srgbRed: 0.45, green: 0.54, blue: 1.0, alpha: 1).cgColor   // readable on light and on dark
        thinkingArc.lineWidth = 2.4
        thinkingArc.lineCap = .round
        thinkingArc.strokeStart = 0
        thinkingArc.strokeEnd = 0.24
        thinkingArc.shadowColor = Self.accent.cgColor
        thinkingArc.shadowOpacity = 0.9
        thinkingArc.shadowRadius = 4
        thinkingArc.shadowOffset = .zero
        thinkingArc.opacity = 0
        visuals.addSublayer(thinkingArc)

        // click ripple, centered on the tip
        ring.bounds = CGRect(x: 0, y: 0, width: 64, height: 64)
        ring.position = Self.yUp(Self.tip)
        ring.path = CGPath(ellipseIn: CGRect(x: 10, y: 10, width: 44, height: 44), transform: nil)
        ring.fillColor = nil
        ring.strokeColor = NSColor.white.withAlphaComponent(0.95).cgColor
        ring.lineWidth = 1.5
        ring.shadowColor = Self.accent.cgColor
        ring.shadowOpacity = 0.9
        ring.shadowRadius = 5
        ring.shadowOffset = .zero
        ring.opacity = 0
        visuals.addSublayer(ring)

        let outline = Self.pointerPath()
        let border = CAShapeLayer()
        place(border)
        border.path = outline
        border.fillColor = NSColor.white.cgColor
        border.strokeColor = NSColor.white.cgColor
        border.lineWidth = 3 // 1.5pt external outline after filling the interior on top
        border.lineJoin = .round
        border.shadowPath = outline
        border.shadowColor = NSColor.black.cgColor
        border.shadowOffset = CGSize(width: 0, height: -1.5)
        border.shadowRadius = 2.5
        border.shadowOpacity = 0.30
        body.addSublayer(border)
        place(glyph)
        glyph.path = outline
        glyph.fillColor = Self.accent.cgColor
        if let mark = Self.mascot {
            border.isHidden = true
            glyph.path = nil
            glyph.contents = mark
            glyph.contentsGravity = .resizeAspect
            glyph.contentsScale = 3
            glyph.bounds.size = CGSize(width: 32, height: 32)
            glyph.anchorPoint = CGPoint(x: 3.0 / 32, y: 1.0 - 3.0 / 32)
            glyph.shadowColor = NSColor.white.cgColor
            glyph.shadowRadius = 1.6
            glyph.shadowOffset = .zero
            glyph.shadowOpacity = 0.95
        }
        body.addSublayer(glyph)
        visuals.addSublayer(body)

        // caption pill (adapts to light/dark appearance)
        captionBox.cornerRadius = 13
        captionBox.cornerCurve = .continuous
        captionBox.borderWidth = 0.5
        captionBox.shadowColor = NSColor.black.cgColor
        captionBox.shadowOffset = CGSize(width: 0, height: -2)
        captionBox.opacity = 0
        captionSheen.startPoint = CGPoint(x: 0.5, y: 1)
        captionSheen.endPoint = CGPoint(x: 0.5, y: 0.35)
        captionSheen.cornerRadius = 13
        captionSheen.cornerCurve = .continuous
        captionBox.addSublayer(captionSheen)
        captionText.font = NSFont.systemFont(ofSize: 12, weight: .medium)
        captionText.fontSize = 12
        captionText.alignmentMode = .left
        captionText.truncationMode = .end
        captionText.contentsScale = NSScreen.main?.backingScaleFactor ?? 2
        captionBox.addSublayer(captionText)
        holder.addSublayer(captionBox)
        applyCaptionAppearance(dark: Self.isDarkAppearance)
    }

    // MARK: geometry helpers

    private static func yUp(_ p: CGPoint) -> CGPoint { CGPoint(x: p.x, y: box.height - p.y) }

    private static func pointerPath() -> CGPath {
        let path = CGMutablePath()
        func p(_ x: CGFloat, _ y: CGFloat) -> CGPoint { yUp(CGPoint(x: x, y: y)) }
        path.move(to: p(3.06, 5.62))
        path.addQuadCurve(to: p(5.62, 3.06), control: p(1.66, 1.66))
        path.addLine(to: p(21.62, 8.72))
        path.addQuadCurve(to: p(21.55, 10.63), control: p(24.64, 9.79))
        path.addLine(to: p(15.48, 12.29))
        path.addQuadCurve(to: p(12.29, 15.48), control: p(12.97, 12.97))
        path.addLine(to: p(10.63, 21.55))
        path.addQuadCurve(to: p(8.72, 21.62), control: p(9.79, 24.64))
        path.closeSubpath()
        return path
    }

    // MARK: states

    public func startBreathing() {
        guard !reduced else { stopBreathing(); return }
        guard glow.animation(forKey: "breath") == nil else { return }
        let g = CABasicAnimation(keyPath: "opacity")
        g.fromValue = 0.55; g.toValue = 0.95; g.duration = 3.4; g.autoreverses = true; g.repeatCount = .infinity
        g.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
        glow.add(g, forKey: "breath")
        let s = CABasicAnimation(keyPath: "transform.scale")
        s.fromValue = 1.0; s.toValue = 1.035; s.duration = 3.4; s.autoreverses = true; s.repeatCount = .infinity
        s.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
        body.add(s, forKey: "breath")
    }

    /// An accessibility change applies to already-running animations, not only the next flight.
    public func settleMotion() {
        stopBreathing()
        holder.removeAnimation(forKey: "fly")
        visuals.removeAllAnimations()
        thinkingArc.removeAllAnimations()
        ring.removeAllAnimations()
    }

    public func stopBreathing() {
        glow.removeAnimation(forKey: "breath")
        body.removeAnimation(forKey: "breath")
    }

    /// Calm waiting indicator while the model thinks: a soft arc circles the pointer.
    public func setThinking(_ on: Bool) {
        if reduced { thinkingArc.removeAllAnimations(); thinkingArc.opacity = on ? 1 : 0; return }
        if on {
            guard thinkingArc.animation(forKey: "spin") == nil else { return }
            let r = CABasicAnimation(keyPath: "transform.rotation.z")
            r.fromValue = 0; r.toValue = -2 * Double.pi; r.duration = 1.7; r.repeatCount = .infinity
            r.timingFunction = CAMediaTimingFunction(name: .linear)
            thinkingArc.add(r, forKey: "spin")
            let f = CABasicAnimation(keyPath: "opacity")
            f.fromValue = thinkingArc.presentation()?.opacity ?? 0; f.toValue = 1; f.duration = 0.25
            thinkingArc.opacity = 1
            thinkingArc.add(f, forKey: "fade")
        } else {
            guard thinkingArc.opacity > 0 else { return }
            let f = CABasicAnimation(keyPath: "opacity")
            f.fromValue = thinkingArc.presentation()?.opacity ?? 1; f.toValue = 0; f.duration = 0.25
            thinkingArc.opacity = 0
            thinkingArc.add(f, forKey: "fade")
            thinkingArc.removeAnimation(forKey: "spin")
        }
    }

    public func fadeIn(duration: CFTimeInterval = 0.22) {
        let a = CABasicAnimation(keyPath: "opacity")
        a.fromValue = 0; a.toValue = 1; a.duration = duration
        holder.opacity = 1
        holder.add(a, forKey: "fade")
        guard !reduced else { return }
        let s = CASpringAnimation(keyPath: "transform.scale")
        s.fromValue = 0.6; s.toValue = 1; s.stiffness = 260; s.damping = 18; s.mass = 1
        s.duration = s.settlingDuration
        visuals.add(s, forKey: "appear")
    }

    public func fadeOut(duration: CFTimeInterval = 0.28, completion: (@MainActor () -> Void)? = nil) {
        CATransaction.begin()
        CATransaction.setCompletionBlock { MainActor.assumeIsolated { completion?() } }
        let a = CABasicAnimation(keyPath: "opacity")
        a.fromValue = holder.presentation()?.opacity ?? 1; a.toValue = 0; a.duration = duration
        a.timingFunction = CAMediaTimingFunction(name: .easeIn)
        holder.opacity = 0
        holder.add(a, forKey: "fade")
        CATransaction.commit()
    }

    /// Flight along an arc with soft take-off and a hint of overshoot. `completion` runs when the cursor has arrived.
    public func fly(to point: CGPoint, speed: CursorSpeed, completion: (@MainActor () -> Void)? = nil) {
        let from = holder.presentation()?.position ?? holder.position
        let flight = CursorFlight(from: from, to: point, speed: speed)
        holder.removeAnimation(forKey: "fly")
        visuals.removeAnimation(forKey: "bank")
        holder.position = point
        guard !reduced, flight.duration > 0, hypot(point.x - from.x, point.y - from.y) > 1 else { completion?(); return }
        let (pts, keys) = flight.samples()
        CATransaction.begin()
        CATransaction.setCompletionBlock { MainActor.assumeIsolated { completion?() } }
        let k = CAKeyframeAnimation(keyPath: "position")
        k.values = pts.map { NSValue(point: $0) }
        k.keyTimes = keys.map { NSNumber(value: $0) }
        k.calculationMode = .linear
        k.duration = flight.duration
        if Self.mascot != nil {
            let direction = max(-1, min(1, (point.x - from.x) / 180))
            let bank = CAKeyframeAnimation(keyPath: "transform.rotation.z")
            bank.values = [0, -0.14 * direction, 0.035 * direction, 0]
            bank.keyTimes = [0, 0.42, 0.85, 1]
            bank.duration = flight.duration
            bank.calculationMode = .cubic
            visuals.add(bank, forKey: "bank")
        }
        holder.add(k, forKey: "fly")
        CATransaction.commit()
    }

    /// Stops a flight where the cursor is right now (a stop in the middle of a move).
    public func cancelFlight() {
        let pos = holder.presentation()?.position ?? holder.position
        holder.removeAnimation(forKey: "fly")
        visuals.removeAnimation(forKey: "bank")
        holder.position = pos
    }

    /// A click you can feel: the pointer squeezes and springs back, a soft ring leaves the tip.
    public func click() {
        guard !reduced else { return }
        let sq = CASpringAnimation(keyPath: "transform.scale")
        sq.fromValue = 0.80; sq.toValue = 1.0
        sq.stiffness = 420; sq.damping = 15; sq.mass = 1
        sq.duration = sq.settlingDuration
        visuals.add(sq, forKey: "squeeze")
        ripple(strong: true)
    }

    /// Quiet confirmation for steps without a target.
    public func ripple(strong: Bool) {
        guard !reduced else { return }
        let g = CAAnimationGroup()
        let s = CABasicAnimation(keyPath: "transform.scale"); s.fromValue = 0.35; s.toValue = strong ? 1.55 : 1.0
        let o = CAKeyframeAnimation(keyPath: "opacity"); o.values = [strong ? 0.85 : 0.5, 0]; o.keyTimes = [0, 1]
        g.animations = [s, o]
        g.duration = strong ? 0.55 : 0.4
        g.timingFunction = CAMediaTimingFunction(name: .easeOut)
        ring.add(g, forKey: "ripple")
    }

    /// A step that failed: a short sideways shake.
    public func shake() {
        guard !reduced else { return }
        let a = CAKeyframeAnimation(keyPath: "transform.translation.x")
        a.values = [0, -5, 5, -3, 3, 0]
        a.duration = 0.32
        visuals.add(a, forKey: "shake")
    }

    // MARK: caption

    private static var isDarkAppearance: Bool {
        NSApp?.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
    }

    public func applyCaptionAppearance(dark: Bool, scale: CGFloat? = nil) {
        if let scale { captionText.contentsScale = scale }
        if dark {
            captionBox.backgroundColor = NSColor(white: 0.12, alpha: 0.84).cgColor
            captionBox.borderColor = NSColor.white.withAlphaComponent(0.16).cgColor
            captionBox.shadowOpacity = 0.36
            captionBox.shadowRadius = 10
            captionSheen.colors = [NSColor.white.withAlphaComponent(0.14).cgColor, NSColor.white.withAlphaComponent(0).cgColor]
            captionText.foregroundColor = NSColor.white.cgColor
        } else {
            captionBox.backgroundColor = NSColor(white: 0.98, alpha: 0.90).cgColor
            captionBox.borderColor = NSColor.black.withAlphaComponent(0.10).cgColor
            captionBox.shadowOpacity = 0.16
            captionBox.shadowRadius = 8
            captionSheen.colors = [NSColor.white.withAlphaComponent(0.55).cgColor, NSColor.white.withAlphaComponent(0).cgColor]
            captionText.foregroundColor = NSColor(white: 0.10, alpha: 1).cgColor
        }
    }

    public func setCaption(_ text: String?, flipLeft: Bool, flipUp: Bool = false, dark: Bool? = nil, scale: CGFloat? = nil) {
        guard let text, !text.isEmpty, CursorSpeed.stored != .off else {
            fadeCaption(to: 0)
            return
        }
        applyCaptionAppearance(dark: dark ?? Self.isDarkAppearance, scale: scale)
        let shown = text.count > 46 ? String(text.prefix(45)) + "…" : text
        let font = NSFont.systemFont(ofSize: 12, weight: .medium)
        let w = ceil((shown as NSString).size(withAttributes: [.font: font]).width)
        let size = CGSize(width: min(w + 22, 236), height: 26)
        let y = Self.box.height - Self.tip.y + (flipUp ? 20 : -20 - size.height)
        let origin = flipLeft
            ? CGPoint(x: Self.tip.x - 14 - size.width, y: y)
            : CGPoint(x: Self.tip.x + 14, y: y)
        captionBox.frame = CGRect(origin: origin, size: size)
        captionSheen.frame = captionBox.bounds
        captionText.frame = CGRect(x: 11, y: 5, width: size.width - 22, height: 16)
        captionText.string = shown
        fadeCaption(to: 1)
    }

    /// Frames only: show the caption at once, without its fade.
    func removeCaptionAnimation() {
        captionBox.removeAllAnimations()
        captionBox.opacity = 1
    }

    private func fadeCaption(to value: Float) {
        guard captionBox.opacity != value else { return }
        let a = CABasicAnimation(keyPath: "opacity")
        a.fromValue = captionBox.presentation()?.opacity ?? captionBox.opacity
        a.toValue = value
        a.duration = 0.18
        captionBox.opacity = value
        captionBox.add(a, forKey: "fade")
    }

    // MARK: reset

    public func removeAllAnimations() {
        for l in [holder, visuals, glow, thinkingArc, ring, body, captionBox] { l.removeAllAnimations() }
        thinkingArc.opacity = 0
        captionBox.opacity = 0
        visuals.transform = CATransform3DIdentity
    }

    // MARK: static poses (for the frames in docs/cursor and for tests)

    /// Sets a still state without animations. `squeeze` scales the pointer, `ring` is 0…1 progress of the ripple.
    public func pose(squeeze: CGFloat = 1, ring progress: CGFloat? = nil, thinking: Bool = false, glowOpacity: Float = 0.75) {
        removeAllAnimations()
        holder.opacity = 1
        glow.opacity = glowOpacity
        visuals.transform = CATransform3DMakeScale(squeeze, squeeze, 1)
        if let p = progress {
            let scale = 0.35 + (1.55 - 0.35) * p
            ring.transform = CATransform3DMakeScale(scale, scale, 1)
            ring.opacity = Float(0.85 * (1 - p))
        } else {
            ring.opacity = 0
        }
        thinkingArc.opacity = thinking ? 1 : 0
    }
}

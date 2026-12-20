import AppKit
import QuartzCore
import SkyDriveCore

/// The agent's cursor: an original soft glass pointer with a light glow. Only Core Animation: the animations below run in the
/// render server, so the main thread does nothing while the cursor rests or flies.
@MainActor
public final class AgentCursor {
    // Geometry (points). The pointer's tip is the hot spot; everything is laid out in a 44×44 box, tip at 5,5 from the top-left.
    static let box = CGSize(width: 44, height: 44)
    static let tip = CGPoint(x: 5, y: 5)
    static let centroid = CGPoint(x: 19, y: 19.5)

    /// Moves with the flight; the caption rides along.
    public let holder = CALayer()
    /// Everything that squeezes on a click.
    private let visuals = CALayer()
    private let glow = CAGradientLayer()
    private let thinkingArc = CAShapeLayer()
    private let ring = CAShapeLayer()
    private let body = CALayer()
    private let shadowShape = CAShapeLayer()
    private let fill = CAGradientLayer()
    private let highlight = CAGradientLayer()
    private let rim = CAShapeLayer()
    private let captionBox = CALayer()
    private let captionSheen = CAGradientLayer()
    private let captionText = CATextLayer()

    static let accent = NSColor(srgbRed: 0.56, green: 0.64, blue: 1.0, alpha: 1)
    static let accentSoft = NSColor(srgbRed: 0.45, green: 0.78, blue: 1.0, alpha: 1)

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
        glow.bounds = CGRect(x: 0, y: 0, width: 76, height: 76)
        glow.position = c
        glow.type = .radial
        glow.colors = [Self.accent.withAlphaComponent(0.42).cgColor, Self.accentSoft.withAlphaComponent(0.14).cgColor, Self.accent.withAlphaComponent(0).cgColor]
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

        // soft contact shadow under the glass drop (opacity=1 with nil fill so shadowPath renders crisply)
        let outline = Self.teardrop(tip: CGPoint(x: 5, y: 5), center: CGPoint(x: 19.5, y: 19.5), radius: 11.5, tipRadius: 3)
        shadowShape.bounds = CGRect(origin: .zero, size: box)
        place(shadowShape)
        shadowShape.path = nil
        shadowShape.fillColor = nil
        shadowShape.shadowPath = outline
        shadowShape.shadowColor = NSColor(srgbRed: 0.05, green: 0.06, blue: 0.2, alpha: 1).cgColor
        shadowShape.shadowOpacity = 0.28
        shadowShape.shadowRadius = 6
        shadowShape.shadowOffset = CGSize(width: 0, height: -2)
        shadowShape.opacity = 1
        body.addSublayer(shadowShape)

        // thin dark-blue contour outside the white rim: keeps the pointer readable on white
        let outer = CAShapeLayer()
        place(outer)
        outer.path = outline
        outer.fillColor = nil
        outer.strokeColor = NSColor(srgbRed: 0.32, green: 0.41, blue: 0.78, alpha: 0.45).cgColor
        outer.lineWidth = 3.1
        outer.lineJoin = .round
        body.addSublayer(outer)

        place(fill)
        fill.colors = [
            NSColor(srgbRed: 0.62, green: 0.80, blue: 1.0, alpha: 0.96).cgColor,
            NSColor(srgbRed: 0.50, green: 0.58, blue: 1.0, alpha: 0.94).cgColor,
            NSColor(srgbRed: 0.62, green: 0.46, blue: 0.98, alpha: 0.92).cgColor,
        ]
        fill.locations = [0, 0.55, 1]
        fill.startPoint = CGPoint(x: 0, y: 1)
        fill.endPoint = CGPoint(x: 1, y: 0)
        let fillMask = CAShapeLayer()
        fillMask.frame = CGRect(origin: .zero, size: box)
        fillMask.path = outline
        fill.mask = fillMask
        body.addSublayer(fill)

        place(highlight)
        highlight.colors = [NSColor.white.withAlphaComponent(0.85).cgColor, NSColor.white.withAlphaComponent(0.0).cgColor]
        highlight.startPoint = CGPoint(x: 0, y: 1)
        highlight.endPoint = CGPoint(x: 0.75, y: 0.25)
        let hiMask = CAShapeLayer()
        hiMask.frame = CGRect(origin: .zero, size: box)
        hiMask.path = Self.teardrop(tip: CGPoint(x: 8.5, y: 8.5), center: CGPoint(x: 17.5, y: 17.5), radius: 5.4, tipRadius: 2)
        highlight.mask = hiMask
        body.addSublayer(highlight)

        place(rim)
        rim.path = outline
        rim.fillColor = nil
        rim.strokeColor = NSColor.white.withAlphaComponent(0.96).cgColor
        rim.lineWidth = 1.5
        rim.lineJoin = .round
        body.addSublayer(rim)
        visuals.addSublayer(body)

        // caption pill (adapts to light/dark appearance)
        captionBox.cornerRadius = 12
        captionBox.cornerCurve = .continuous
        captionBox.borderWidth = 0.5
        captionBox.shadowColor = NSColor.black.cgColor
        captionBox.shadowOffset = CGSize(width: 0, height: -2)
        captionBox.opacity = 0
        captionSheen.startPoint = CGPoint(x: 0.5, y: 1)
        captionSheen.endPoint = CGPoint(x: 0.5, y: 0.35)
        captionSheen.cornerRadius = 12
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

    /// A drop lying at 45°: the tip is the hot spot, the belly is a circle. Points are given from the top-left.
    static func teardrop(tip t: CGPoint, center c: CGPoint, radius r: CGFloat, tipRadius: CGFloat) -> CGPath {
        let dx = t.x - c.x, dy = t.y - c.y
        let d = (dx * dx + dy * dy).squareRoot()
        let phi = atan2(dy, dx)
        let beta = acos(r / d)
        let a1 = phi + beta, a2 = phi - beta
        let p1 = CGPoint(x: c.x + r * cos(a2), y: c.y + r * sin(a2))   // right tangent point
        let p2 = CGPoint(x: c.x + r * cos(a1), y: c.y + r * sin(a1))   // left tangent point
        let path = CGMutablePath()
        path.move(to: p2)
        path.addArc(tangent1End: t, tangent2End: p1, radius: tipRadius)
        path.addLine(to: p1)
        path.addArc(center: c, radius: r, startAngle: a2, endAngle: a1 + 2 * .pi, clockwise: false)
        path.closeSubpath()
        // y grows downward in the numbers above, up in the layer
        var flip = CGAffineTransform(a: 1, b: 0, c: 0, d: -1, tx: 0, ty: box.height)
        return path.copy(using: &flip) ?? path
    }

    // MARK: states

    public func startBreathing() {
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

    public func stopBreathing() {
        glow.removeAnimation(forKey: "breath")
        body.removeAnimation(forKey: "breath")
    }

    /// Calm waiting indicator while the model thinks: a soft arc circles the pointer.
    public func setThinking(_ on: Bool) {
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
        holder.position = point
        guard flight.duration > 0, hypot(point.x - from.x, point.y - from.y) > 1 else { completion?(); return }
        let (pts, keys) = flight.samples()
        CATransaction.begin()
        CATransaction.setCompletionBlock { MainActor.assumeIsolated { completion?() } }
        let k = CAKeyframeAnimation(keyPath: "position")
        k.values = pts.map { NSValue(point: $0) }
        k.keyTimes = keys.map { NSNumber(value: $0) }
        k.calculationMode = .linear
        k.duration = flight.duration
        holder.add(k, forKey: "fly")
        CATransaction.commit()
    }

    /// Stops a flight where the cursor is right now (a stop in the middle of a move).
    public func cancelFlight() {
        let pos = holder.presentation()?.position ?? holder.position
        holder.removeAnimation(forKey: "fly")
        holder.position = pos
    }

    /// A click you can feel: the pointer squeezes and springs back, a soft ring leaves the tip.
    public func click() {
        let sq = CASpringAnimation(keyPath: "transform.scale")
        sq.fromValue = 0.80; sq.toValue = 1.0
        sq.stiffness = 420; sq.damping = 15; sq.mass = 1
        sq.duration = sq.settlingDuration
        visuals.add(sq, forKey: "squeeze")
        ripple(strong: true)
    }

    /// Quiet confirmation for steps without a target.
    public func ripple(strong: Bool) {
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

    public func setCaption(_ text: String?, flipLeft: Bool, dark: Bool? = nil, scale: CGFloat? = nil) {
        guard let text, !text.isEmpty, CursorSpeed.stored != .off else {
            fadeCaption(to: 0)
            return
        }
        applyCaptionAppearance(dark: dark ?? Self.isDarkAppearance, scale: scale)
        let shown = text.count > 46 ? String(text.prefix(45)) + "…" : text
        let font = NSFont.systemFont(ofSize: 12, weight: .medium)
        let w = ceil((shown as NSString).size(withAttributes: [.font: font]).width)
        let size = CGSize(width: w + 22, height: 24)
        let origin = flipLeft
            ? CGPoint(x: Self.tip.x - 16 - size.width, y: -6)
            : CGPoint(x: Self.tip.x + 30, y: -6)
        captionBox.frame = CGRect(origin: origin, size: size)
        captionSheen.frame = captionBox.bounds
        captionText.frame = CGRect(x: 11, y: 4, width: size.width - 22, height: 16)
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

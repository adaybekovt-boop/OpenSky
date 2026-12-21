import AppKit
import QuartzCore
import SkyDriveCore

/// Transparent, click-through window above everything on one display. It holds that display's cursor, target ring and flash.
@MainActor
final class OverlayWindow: NSWindow {
    let cursor = AgentCursor()
    let targetRing = CAShapeLayer()
    let flash = CAShapeLayer()
    let displayID: CGDirectDisplayID

    init(screen: NSScreen) {
        self.displayID = (screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value ?? 0
        super.init(contentRect: screen.frame, styleMask: .borderless, backing: .buffered, defer: false)
        isOpaque = false
        backgroundColor = .clear
        hasShadow = false
        ignoresMouseEvents = true
        level = .screenSaver
        collectionBehavior = [.canJoinAllSpaces, .stationary, .fullScreenAuxiliary, .ignoresCycle]
        isReleasedWhenClosed = false
        RecordingVisibility.register(self)   // hidden from recordings unless demo mode; never in the agent's own screenshots
        let v = NSView(frame: NSRect(origin: .zero, size: screen.frame.size))
        v.setAccessibilityElement(false)
        v.wantsLayer = true
        contentView = v
        let root = v.layer ?? CALayer()
        for l in [targetRing, flash] {
            l.fillColor = nil
            l.opacity = 0
            root.addSublayer(l)
        }
        targetRing.strokeColor = AgentCursor.accent.withAlphaComponent(0.85).cgColor
        targetRing.fillColor = AgentCursor.accent.withAlphaComponent(0.06).cgColor
        targetRing.lineWidth = 1.5
        targetRing.shadowColor = AgentCursor.accent.cgColor
        targetRing.shadowOpacity = 0.35
        targetRing.shadowRadius = 4
        targetRing.shadowOffset = .zero
        flash.fillColor = AgentCursor.accentSoft.withAlphaComponent(0.22).cgColor
        flash.strokeColor = NSColor.white.withAlphaComponent(0.9).cgColor
        flash.lineWidth = 1.5
        root.addSublayer(cursor.holder)
        cursor.holder.opacity = 0
    }

    func roundedPath(_ r: CGRect) -> CGPath {
        CGPath(roundedRect: r, cornerWidth: min(10, r.height / 2), cornerHeight: min(10, r.height / 2), transform: nil)
    }

    func showTarget(_ rect: CGRect) {
        let r = rect.insetBy(dx: -6, dy: -6)
        targetRing.path = roundedPath(r)
        let a = CABasicAnimation(keyPath: "opacity")
        a.fromValue = 0; a.toValue = 1; a.duration = 0.16
        targetRing.opacity = 1
        targetRing.add(a, forKey: "in")
    }

    func hideTarget() {
        guard targetRing.opacity > 0 else { return }
        let a = CABasicAnimation(keyPath: "opacity")
        a.fromValue = targetRing.presentation()?.opacity ?? 1; a.toValue = 0; a.duration = 0.25
        targetRing.opacity = 0
        targetRing.add(a, forKey: "out")
    }

    /// The target flashes once when the click lands.
    func flashTarget(_ rect: CGRect) {
        guard !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else { return }
        let r = rect.insetBy(dx: -4, dy: -4)
        flash.path = roundedPath(r)
        let g = CAAnimationGroup()
        let o = CAKeyframeAnimation(keyPath: "opacity"); o.values = [0, 1, 0]; o.keyTimes = [0, 0.18, 1]
        let s = CABasicAnimation(keyPath: "transform"); s.fromValue = CATransform3DIdentity
        let cx = r.midX, cy = r.midY
        var t = CATransform3DMakeTranslation(cx, cy, 0); t = CATransform3DScale(t, 1.06, 1.06, 1); t = CATransform3DTranslate(t, -cx, -cy, 0)
        s.fromValue = NSValue(caTransform3D: t); s.toValue = NSValue(caTransform3D: CATransform3DIdentity)
        g.animations = [o, s]; g.duration = 0.5; g.timingFunction = CAMediaTimingFunction(name: .easeOut)
        flash.add(g, forKey: "flash")
    }
}

/// Shows what the agent is doing: the cursor flies to the target, rings it, clicks; a short caption rides along.
/// It never delays an action: events arrive fire-and-forget and all animation runs in the render server.
@MainActor
public final class OverlayController {
    public var onStop: (@MainActor () -> Void)? {
        didSet { stopPanel.onStop = onStop }
    }
    public private(set) var phase: AgentPhase = .idle
    /// For the menu bar icon and for starting / ending the input monitor.
    public var onScreensChanged: (@MainActor () -> Void)?
    public var onPhase: (@MainActor (AgentPhase) -> Void)?
    /// «Да» / «Нет» pressed on the card (Return / Esc included), for the question still waiting only.
    public var onAnswer: (@MainActor (Bool) -> Void)?
    /// Shared with the view model: which events are stale, and what sounds.
    public var interaction: InteractionModel?
    /// Whether the island's own «Стоп» is drawn right now.
    public var islandShowsStop: (@MainActor () -> Bool)?
    /// The question the broker is waiting on now.
    public var pendingRequest: (@MainActor () -> ConfirmationRequest?)?
    private var binding = QuestionBinding<ConfirmationRequest>()
    /// «Открыть» on a permission card: the app opens the matching pane of System Settings.
    public var onOpenPermission: (@MainActor (String) -> Void)? {
        didSet { card.onOpenPermission = onOpenPermission }
    }
    /// The person ticked or unticked an item of a list on the question card.
    public var onSelectionChanged: (@MainActor (Set<Int>) -> Void)? {
        didSet { card.onSelectionChanged = onSelectionChanged }
    }
    /// «Отменить» pressed on the card after a reversible command.
    public var onUndo: (@MainActor () -> Void)? {
        didSet { card.onUndo = onUndo }
    }
    /// The question was answered, timed out or cancelled: its card goes away, and only its card.
    public func dismissQuestion() {
        binding.resolve()
        if card.isShowingQuestion { card.dismiss() }
    }

    /// What a result claims and what is behind it. A confirmed one needs no card: the island says it.
    public func showResult(_ result: ResultPresentation) {
        let seconds: TimeInterval
        switch result.kind {
        case .done: return
        case .stopped, .declined: if result.detail == nil { return }; seconds = 6
        case .failed, .partial: if justPinned { return }; seconds = 8
        case .answer: if justPinned { return }; seconds = max(6, min(20, Double(result.detail?.count ?? 0) / 12))
        case .draft, .preview, .unverified, .needsYes: seconds = 9
        }
        card.showResult(result.title, detail: result.detail, seconds: seconds)
    }

    /// «Стоп» was pressed in the app: nothing of that run stays on screen.
    public func runStopped() {
        binding.resolve()
        flightToken += 1
        current?.cursor.cancelFlight()
        current?.cursor.setThinking(false)
        current?.hideTarget()
        card.dismissForStop()
        stopPanel.hide()
        if visible { setCaption("Остановлено"); scheduleHide(after: 0.7) }
    }

    private func answered(_ yes: Bool) {
        if let pendingRequest {
            guard let id = binding.id, binding.mayAnswer(id: id, pending: pendingRequest()) else {
                binding.resolve()
                showPendingQuestion()
                return
            }
        }
        binding.resolve()
        onAnswer?(yes)
    }

    /// The broker's current question gets its card (two parallel steps can ask at once; only one is being waited on).
    public func showPendingQuestion() {
        guard let request = pendingRequest?() else { return }
        ask(request)
    }

    private func ask(_ request: ConfirmationRequest) {
        let shown = binding.present(request)
        guard shown.isNew else { return }
        card.showQuestion(request)
        interaction?.sounds.question(id: shown.id)
    }
    /// A short note under the notch (an error line, for instance).
    public func showNote(_ lines: [String], seconds: TimeInterval = 4) { card.showNote(lines, seconds: seconds) }
    /// The oval under the notch appeared or went away: cards move with it, and StopPanel avoids duplicating the oval's stop button.
    public func layoutChanged() {
        card.reposition()
        syncStopPanelVisibility()
    }
    public var isAskingQuestion: Bool { card.isShowingQuestion }
    /// A sticker went up in the last two seconds (its run's error line would only cover it).
    public var justPinned: Bool { Date().timeIntervalSince(stickers.lastPlaced) < 2 }

    /// The cursor flies to what a sticker is about and rings it for a moment.
    private var pointingUntil = Date.distantPast
    private func pointAt(_ near: CGRect?) {
        guard let r = near, cursorEnabled, !suspended else { return }
        show()
        current?.cursor.setThinking(false)
        let center = CGPoint(x: r.midX, y: r.midY)
        let ring = r.width > 420 || r.height > 120 ? CGRect(x: center.x - 24, y: center.y - 18, width: 48, height: 36) : r.insetBy(dx: -6, dy: -6)
        pointingUntil = Date().addingTimeInterval(2.2)
        let token = flightToken + 1
        fly(to: center, ringRect: ring) { [weak self] in
            self?.current?.cursor.ripple(strong: false)
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.6) { [weak self] in
                MainActor.assumeIsolated { if let self, self.flightToken == token { self.current?.hideTarget() } }
            }
        }
    }

    private var windows: [CGDirectDisplayID: OverlayWindow] = [:]
    private var current: OverlayWindow?
    private var visible = false
    private var suspended = false
    private var hideWork: DispatchWorkItem?
    private let stopPanel = StopPanel()
    private let card = CardPanel()
    private let stickers = StickerBoard()
    private var screenObserver: NSObjectProtocol?
    private var motionObserver: NSObjectProtocol?
    /// Bumped whenever pending completions must not fire any more: a new flight, a stop, a hide.
    private var flightToken = 0
    private var hideEpoch = 0

    public init() {
        card.onAnswer = { [weak self] yes in self?.answered(yes) }
        motionObserver = NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.visible else { return }
                if NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
                    self.flightToken += 1
                    for window in self.windows.values {
                        window.cursor.settleMotion()
                        window.flash.removeAllAnimations()
                    }
                } else { self.current?.cursor.startBreathing() }
                self.current?.cursor.setThinking(self.phase == .thinking)
            }
        }
        screenObserver = NotificationCenter.default.addObserver(forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.screensChanged() }
        }
    }

    /// The sink the engine and the model agent write to.
    public nonisolated var sink: any AgentEventSink { OverlayEventSink(controller: self) }

    private var cursorEnabled: Bool { CursorSpeed.stored != .off }
    /// Step i of n has started (the island shows what is being done).
    public var onStep: ((Int, Int, String) -> Void)?
    /// The model is slow to answer (true) or answering again (false).
    public var onConnection: ((Bool) -> Void)?

    /// The engine waits on this before a visible step: the pointer flies to `rect` (global, top-left origin),
    /// «clicks» when asked, and the step runs once it has arrived. Never waits longer than 0.7 s.
    public func reach(_ rect: CGRect, caption: String, click: Bool) async {
        guard cursorEnabled, !suspended else { return }
        CATransaction.begin(); CATransaction.setDisableActions(true)
        show()
        current?.cursor.setThinking(false)
        setCaption(caption)
        CATransaction.commit()
        let center = CGPoint(x: rect.midX, y: rect.midY)
        let ring = rect.width > 420 || rect.height > 120 ? CGRect(x: center.x - 18, y: center.y - 14, width: 36, height: 28) : rect
        let once = ReachOnce()
        await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
            once.resume = { c.resume() }
            fly(to: CursorAim.point(in: ring), ringRect: ring) { [weak self] in
                if click, let self, let w = self.current {
                    w.cursor.click()
                    if let l = self.local(of: ring, in: w) { w.flashTarget(l) }
                }
                once.fire()
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.7) { MainActor.assumeIsolated { once.fire() } }
        }
    }

    // MARK: events

    /// Whose an event is: a run's (dropped once the run is stopped or replaced), a clean-up, or a timer's.
    static func eventClass(_ event: AgentEvent) -> RunGate.EventClass {
        switch event {
        case .stepStarted, .stepFinished, .caption, .confirmation, .replyStreaming, .planPreview, .permissionNeeded, .sticker:
            return .run
        case .phase(let phase): return phase == .idle ? .cleanup : .run
        case .connection(let slow): return slow ? .run : .cleanup
        case .reply(let text): return text == "Таймер сработал" || text.hasPrefix("Таймер: ") ? .timer : .run
        case .stopped, .overlaySuspended, .stickersCleared, .undoAvailable: return .cleanup
        }
    }

    public func handle(_ event: AgentEvent) {
        if let interaction, !interaction.gate.admits(Self.eventClass(event)) { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }
        switch event {
        case .phase(let p):
            phase = p
            onPhase?(p)
            switch p {
            case .listening: break
            case .thinking:
                show(); current?.cursor.setThinking(true); syncStopPanelVisibility()
            case .acting, .awaitingConfirmation:
                show(); current?.cursor.setThinking(false); syncStopPanelVisibility()
            case .idle:
                stopPanel.hide()
                scheduleHide(after: max(1.3, pointingUntil.timeIntervalSinceNow))
            }
        case .connection(let slow):
            onConnection?(slow)
        case .stepStarted(let index, let total, let caption, let target):
            onStep?(index, total, caption)
            show()
            current?.cursor.setThinking(false)
            setCaption(caption)
            if let t = target { fly(to: t, ringRect: CGRect(x: t.x - 18, y: t.y - 14, width: 36, height: 28), then: nil) }
        case .stepFinished(_, let ok, let rect):
            current?.hideTarget()
            guard cursorEnabled, let w = current else { break }
            if let r = rect, ok {
                // A quiet landing: the step was sent. Whether it worked is for the result to say.
                fly(to: CursorAim.point(in: r), ringRect: r, then: { [weak self] in
                    self?.current?.cursor.ripple(strong: false)
                    self?.current?.hideTarget()
                })
            } else if !ok {
                w.cursor.shake()
            }
        case .caption(let text):
            setCaption(text)
        case .confirmation(let request):
            // The event can run ahead of the broker's queue: the card always shows the question that is waited on.
            ask(pendingRequest?() ?? request)
        case .planPreview(let lines):
            card.showNote(lines, seconds: 7)
        case .replyStreaming(let text):
            card.showStreaming(text)
        case .reply(let text):
            card.showNote([text], seconds: max(6, min(15, Double(text.count) / 12)))
        case .permissionNeeded(let title, let reason):
            card.showPermission(title: title, reason: reason)
        case .stopped:
            // Whatever was about to happen on screen does not happen any more: no late click, no late card.
            runStopped()
        case .overlaySuspended(let on):
            setSuspended(on)
        case .sticker(let text, let near):
            // The answer being written was on the card: the whole answer is the sticker now.
            card.dismissNote()
            stickers.place(text, near: near)
            pointAt(near)
        case .stickersCleared:
            stickers.clear()
        case .undoAvailable(let title):
            if let title, !title.isEmpty { card.showUndo(title) } else { card.dismissUndo() }
        }
    }

    // MARK: showing and hiding

    /// Shows the cursor at rest (measurements and manual checks); `hide()` takes it away.
    public func showAtRest() {
        CATransaction.begin(); CATransaction.setDisableActions(true)
        show()
        CATransaction.commit()
    }

    public func hide() { hideNow() }

    private func show() {
        hideWork?.cancel(); hideWork = nil
        guard cursorEnabled else { return }
        if visible { return }
        guard !NSScreen.screens.isEmpty else { return }
        visible = true
        hideEpoch += 1                      // a hide that is still fading out must not close what is shown now
        rebuildWindows()
        guard let screen = NotchLayout.screen else { return }
        current = windows[displayID(of: screen)]
        guard let w = current else { return }
        w.cursor.holder.position = idleAnchor(on: screen)
        w.cursor.fadeIn()
        w.cursor.startBreathing()
        if !suspended { w.orderFrontRegardless() }
    }

    private func scheduleHide(after delay: TimeInterval) {
        hideWork?.cancel()
        let work = DispatchWorkItem { [weak self] in MainActor.assumeIsolated { self?.hideNow() } }
        hideWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    private func hideNow() {
        hideWork?.cancel()
        hideWork = nil
        flightToken += 1
        stopPanel.hide()
        guard visible else { return }
        visible = false
        hideEpoch += 1
        let epoch = hideEpoch
        for w in windows.values {
            w.cursor.stopBreathing()
            w.cursor.cancelFlight()
            w.cursor.setThinking(false)
            w.cursor.setCaption(nil, flipLeft: false)
            w.hideTarget()
            w.cursor.fadeOut { [weak self, weak w] in
                // Only if nothing was shown again in the meantime.
                guard let self, let w, !self.visible, self.hideEpoch == epoch else { return }
                w.cursor.removeAllAnimations()   // nothing keeps running while idle
                w.orderOut(nil)
            }
        }
        current = nil
    }

    private func setSuspended(_ on: Bool) {
        suspended = on
        stopPanel.setSuspended(on)
        stickers.setSuspended(on)
        for w in windows.values {
            if on { w.orderOut(nil) } else if visible { w.orderFrontRegardless() }
        }
    }

    private func rebuildWindows() {
        var fresh: [CGDirectDisplayID: OverlayWindow] = [:]
        for s in NSScreen.screens {
            let id = displayID(of: s)
            if let w = windows[id], w.frame == s.frame { fresh[id] = w } else { fresh[id] = OverlayWindow(screen: s) }
        }
        for (id, w) in windows where fresh[id] !== w { w.orderOut(nil) }
        windows = fresh
        if !suspended { for w in windows.values { w.orderFrontRegardless() } }
    }

    private func screensChanged() {
        flightToken += 1
        current?.cursor.cancelFlight()
        current?.hideTarget()
        onScreensChanged?()
        card.reposition()
        stopPanel.reposition()
        guard visible, !NSScreen.screens.isEmpty else {
            for w in windows.values { w.cursor.removeAllAnimations(); w.orderOut(nil) }
            current = nil
            visible = false
            windows.removeAll()
            return
        }
        let was = current
        rebuildWindows()
        guard let screen = current?.screen ?? NotchLayout.screen else { return }
        let now = windows[displayID(of: screen)]
        if let was, was !== now { was.cursor.stopBreathing(); was.cursor.setThinking(false); was.cursor.holder.opacity = 0 }
        current = now
        if let now, now !== was {
            now.cursor.holder.position = idleAnchor(on: screen)
            now.cursor.fadeIn()
            now.cursor.startBreathing()
            now.cursor.setThinking(phase == .thinking)
            now.cursor.setCaption(lastCaption, flipLeft: flipLeft, flipUp: flipUp)
        }
    }

    /// Own resting position just below the command surface, never sampled from the user’s pointer.
    private func idleAnchor(on screen: NSScreen) -> CGPoint {
        CGPoint(x: screen.frame.width / 2, y: max(30, NotchLayout.belowBarTop(on: screen) - screen.frame.minY - 88))
    }

    private func displayID(of screen: NSScreen) -> CGDirectDisplayID {
        (screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value ?? 0
    }

    private func screenContaining(_ appKitPoint: CGPoint) -> NSScreen {
        NSScreen.screens.first { $0.frame.contains(appKitPoint) } ?? NSScreen.main ?? NSScreen.screens[0]
    }

    // MARK: moving

    /// Global point (origin top-left of the primary display, as the accessibility API reports it) → window and window-local point.
    private func resolve(_ p: CGPoint) -> (OverlayWindow, CGPoint)? {
        guard let primary = NSScreen.screens.first else { return nil }
        let ns = CGPoint(x: p.x, y: primary.frame.height - p.y)
        let screen = screenContaining(ns)
        guard let w = windows[displayID(of: screen)] else { return nil }
        return (w, CGPoint(x: ns.x - screen.frame.minX, y: ns.y - screen.frame.minY))
    }

    private func local(of rect: CGRect, in window: OverlayWindow) -> CGRect? {
        guard let primary = NSScreen.screens.first else { return nil }
        let screen = window.screen ?? primary
        let y = primary.frame.height - rect.maxY
        return CGRect(x: rect.minX - screen.frame.minX, y: y - screen.frame.minY, width: rect.width, height: rect.height)
    }

    private func fly(to globalPoint: CGPoint, ringRect: CGRect, then done: (@MainActor () -> Void)?) {
        flightToken += 1
        let token = flightToken
        guard cursorEnabled, let (w, p) = resolve(globalPoint) else { done?(); return }
        if let targetScreen = w.screen, targetScreen != NotchLayout.screen {
            NotchLayout.activeScreenOverride = targetScreen
            onScreensChanged?()
            card.reposition()
            stopPanel.reposition()
        }
        if let old = current, old !== w {
            // Another display: the old cursor leaves, the new one appears at the target (no flight across the gap).
            old.cursor.cancelFlight()
            old.cursor.stopBreathing()
            old.cursor.setThinking(false)
            old.cursor.setCaption(nil, flipLeft: false)
            old.hideTarget()
            old.cursor.fadeOut(duration: 0.15)
            current = w
            w.cursor.holder.position = p
            w.cursor.fadeIn()
            w.cursor.startBreathing()
            w.cursor.setCaption(lastCaption, flipLeft: flipLeft, flipUp: flipUp)
            if !suspended { w.orderFrontRegardless() }
        }
        if let local = local(of: ringRect, in: w) { w.showTarget(local) }
        flipCaption(left: p.x + 250 > w.frame.width, up: p.y < 46)
        w.cursor.fly(to: p, speed: CursorSpeed.stored) { [weak self] in
            // A newer flight, a stop or a hide cancels this arrival.
            guard let self, self.flightToken == token else { return }
            CATransaction.begin(); CATransaction.setDisableActions(true)
            done?()
            CATransaction.commit()
        }
    }

    // MARK: caption

    private var lastCaption: String?
    private var flipLeft = false
    private var flipUp = false

    private func syncStopPanelVisibility() {
        let active = phase == .thinking || phase == .acting || phase == .awaitingConfirmation
        // The open island has its own «Стоп»; the separate capsule covers for it whenever that button is not on screen.
        if active && !(NotchLayout.pillExpanded && islandShowsStop?() == true) {
            stopPanel.show()
        } else {
            stopPanel.hide()
        }
    }

    private func setCaption(_ text: String?) {
        lastCaption = text
        current?.cursor.setCaption(text, flipLeft: flipLeft, flipUp: flipUp, scale: current?.backingScaleFactor)
    }

    private func flipCaption(left: Bool, up: Bool) {
        guard left != flipLeft || up != flipUp else { return }
        flipLeft = left
        flipUp = up
        current?.cursor.setCaption(lastCaption, flipLeft: left, flipUp: up, scale: current?.backingScaleFactor)
    }
}

@MainActor private final class ReachOnce {
    var resume: (() -> Void)?
    func fire() { let r = resume; resume = nil; r?() }
}

/// Engine → overlay. Returns immediately; the work happens on the main queue in arrival order.
final class OverlayEventSink: AgentEventSink {
    private let controller: OverlayController
    init(controller: OverlayController) { self.controller = controller }
    func emit(_ event: AgentEvent) {
        let c = controller
        DispatchQueue.main.async { MainActor.assumeIsolated { c.handle(event) } }
    }
}

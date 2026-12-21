import AppKit
import Combine
import QuartzCore
import SkyDriveCore
import SwiftUI

/// Whether the notch island rests as a small capsule at the top of the screen or appears only on hotkey.
public enum PillIdleMode: String, CaseIterable, Identifiable, Sendable {
    case compact
    case onDemand

    public var id: String { rawValue }
    public static let defaultsKey = "skydrive.pillIdleMode"
    public static var stored: PillIdleMode {
        get { PillIdleMode(rawValue: UserDefaults.standard.string(forKey: defaultsKey) ?? "") ?? .compact }
        set { UserDefaults.standard.set(newValue.rawValue, forKey: defaultsKey) }
    }
    public var title: String {
        switch self {
        case .compact: return "Компактный"
        case .onDemand: return "По клавише"
        }
    }
}

/// The expanded panel can be dragged by its icon to any of the three top positions.
/// Use visible display coordinates so a side Dock never covers the controls or menu.
enum PillAnchor: String, CaseIterable {
    case left, center, right

    static func nearest(to x: CGFloat, in frame: CGRect) -> PillAnchor {
        let third = frame.width / 3
        if x < frame.minX + third { return .left }
        if x > frame.maxX - third { return .right }
        return .center
    }

    func originX(width: CGFloat, in frame: CGRect) -> CGFloat {
        let room = max(0, frame.width - width)
        let inset = min(room / 2, 16)
        switch self {
        case .left: return (frame.minX + inset).rounded()
        case .center: return (frame.minX + room / 2).rounded()
        case .right: return (frame.minX + room - inset).rounded()
        }
    }
}

/// Geometry for the notch island and cards directly beneath it.
@MainActor
public enum NotchLayout {
    private static let anchorKey = "skydrive.pillAnchor"
    static var anchor = PillAnchor(rawValue: UserDefaults.standard.string(forKey: anchorKey) ?? "") ?? .center {
        didSet { if oldValue != anchor { UserDefaults.standard.set(anchor.rawValue, forKey: anchorKey) } }
    }

    static let compactSize = NSSize(width: 76, height: 26)
    static let compactHoverSize = NSSize(width: 92, height: 28)
    static let pillSize = NSSize(width: 380, height: 44)
    static let gap: CGFloat = 8
    static let compactGap: CGFloat = 6

    /// Currently occupied top bar offset (compact or expanded) so cards slide cleanly underneath.
    static var occupiedHeight: CGFloat = 0
    static var pillExpanded = false
    static var pillVisible: Bool { occupiedHeight > 0 }
    /// The display the capsule and the cards are held on from the call to the end of the scenario. Kept as a display number,
    /// not a screen object: screens are rebuilt when a monitor is plugged or unplugged, the number names the same display.
    static var activeDisplayID: CGDirectDisplayID?

    static var activeScreenOverride: NSScreen? {
        get { activeDisplayID.flatMap { id in NSScreen.screens.first { $0.displayID == id } } }
        set { activeDisplayID = newValue?.displayID }
    }

    /// The held display while it is connected; else the one with the keyboard focus (a monitor taken away mid-scenario).
    static var screen: NSScreen? {
        activeScreenOverride ?? NSScreen.main ?? NSScreen.screens.first
    }

    static var pointerScreen: NSScreen? {
        let mouse = NSEvent.mouseLocation
        return NSScreen.screens.first { $0.frame.contains(mouse) } ?? screen
    }

    /// Where the call happens: the screen of the window the person is working in (the front app's top window), else the one under the pointer.
    static var invocationScreen: NSScreen? { focusScreen ?? pointerScreen }

    static var focusScreen: NSScreen? {
        guard let pid = NSWorkspace.shared.frontmostApplication?.processIdentifier, pid != ProcessInfo.processInfo.processIdentifier,
              let main = NSScreen.screens.first,
              let windows = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]]
        else { return nil }
        for info in windows {      // front to back
            guard (info[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value == pid,
                  (info[kCGWindowLayer as String] as? NSNumber)?.intValue == 0,
                  let raw = info[kCGWindowBounds as String] as? [String: Any],
                  let bounds = CGRect(dictionaryRepresentation: raw as CFDictionary), bounds.width >= 100, bounds.height >= 60 else { continue }
            let frames = NSScreen.screens.map(\.frame)
            if let i = DisplayChoice.screenIndex(forWindowBounds: bounds, frames: frames, mainHeight: main.frame.height) { return NSScreen.screens[i] }
        }
        return nil
    }

    /// The first free line under the menu bar / notch.
    static func belowBarTop(on s: NSScreen) -> CGFloat {
        min(s.visibleFrame.maxY, s.frame.maxY - max(s.safeAreaInsets.top, 0))
    }

    static var belowBarTop: CGFloat {
        guard let s = screen else { return 0 }
        return belowBarTop(on: s)
    }

    static func origin(for size: NSSize, gap: CGFloat, on s: NSScreen? = nil) -> NSPoint {
        guard let s = s ?? screen else { return .zero }
        return NSPoint(x: NotchLayout.anchor.originX(width: size.width, in: s.visibleFrame), y: round(belowBarTop(on: s) - gap - size.height))
    }

    static func pillOrigin() -> NSPoint { origin(for: pillSize, gap: gap) }

    /// Top edge of the cards: directly under the island (whether compact or expanded).
    static var cardTop: CGFloat {
        let offset = occupiedHeight > 0 ? occupiedHeight + gap : 0
        return belowBarTop - gap - offset
    }

    static var shouldHideCompactForFullscreen: Bool {
        !NSMenu.menuBarVisible()
    }
}

@MainActor
final class PillState: ObservableObject {
    @Published var isExpanded = false
    @Published var completed = false
    @Published var focusTrigger = 0
    @Published var hoverMic = false
    @Published var hoverTrailing = false
    @Published var hoverCompact = false
}

/// Morphing Liquid Glass island under the notch: rests as a compact 76×26 capsule (optional),
/// smoothly expands to 432×52 on click or hotkey without recreating its view hierarchy.
@MainActor
public final class NotchPill {
    public var onLayoutChange: (@MainActor () -> Void)?
    public var onToggleMic: (@MainActor () -> Void)?
    public var onExpandFromIdle: (@MainActor () -> Void)?
    public var onClosed: (@MainActor () -> Void)?
    public var isVisible: Bool { state.isExpanded }

    private let viewModel: SkyDriveViewModel
    private let state = PillState()
    private var panel: PillWindow?
    private var glassHolder: NSView?
    private var hideWork: DispatchWorkItem?
    private var hadWork = false
    private var presentationID = 0
    private var hoveringCompact = false
    private let suggestions = SuggestionModel()
    private lazy var suggestPanel = SuggestPanel(model: suggestions)
    private var typingWatch: AnyCancellable?
    private var itemsWatch: AnyCancellable?

    private final class PillWindow: NSPanel {
        var onEscape: (() -> Void)?
        var onToggleMic: (() -> Void)?
        var allowKey = false

        // Only the active command panel owns ⌘D. A browser behind it keeps its own shortcut.
        override func performKeyEquivalent(with event: NSEvent) -> Bool {
            if allowKey, isKeyWindow, event.type == .keyDown, event.keyCode == 2,
               event.modifierFlags.intersection([.command, .option, .control, .shift]) == .command,
               let onToggleMic {
                if !event.isARepeat { onToggleMic() }
                return true
            }
            return super.performKeyEquivalent(with: event)
        }

        override var canBecomeKey: Bool { allowKey }
        override var canBecomeMain: Bool { false }
        override func cancelOperation(_ sender: Any?) { onEscape?() }
    }

    public init(viewModel: SkyDriveViewModel) {
        self.viewModel = viewModel
        suggestPanel.onPick = { [weak self] s in
            guard let self else { return }
            self.viewModel.inputText = s.text
            self.state.focusTrigger += 1
        }
        // The list under the island is on screen exactly while there is something in it.
        itemsWatch = suggestions.$items.removeDuplicates().sink { [weak self] items in
            MainActor.assumeIsolated {
                guard let self else { return }
                if items.isEmpty { self.suggestPanel.hide() } else if self.state.isExpanded { self.suggestPanel.show(count: items.count) }
            }
        }
        // Lines under the island follow what is typed, only while the field is free to type in.
        typingWatch = viewModel.$inputText.removeDuplicates().sink { [weak self] text in
            MainActor.assumeIsolated { self?.refreshSuggestions(typed: text) }
        }
    }

    private func refreshSuggestions(typed: String) {
        let typing = state.isExpanded && !viewModel.isListening && !viewModel.isStartingVoice
            && viewModel.agentPhase == .idle && viewModel.uiState != .running
        guard typing, !typed.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { hideSuggestions(); return }
        suggestions.attach(viewModel.runtime)
        suggestions.update(typed: typed)
    }

    private func hideSuggestions() {
        suggestions.clear()
        suggestPanel.hide()
    }

    // MARK: idle / show / hide

    public func toggle() { isVisible ? hide() : show() }

    public func showIdleIfNeeded() {
        guard !state.isExpanded else { return }
        if PillIdleMode.stored == .compact && !NotchLayout.shouldHideCompactForFullscreen {
            presentCompact(animated: false)
        } else {
            dismissCompletely(animated: false)
        }
    }

    public func applyIdleMode() {
        if state.isExpanded {
            reposition()
            return
        }
        if PillIdleMode.stored == .compact && !NotchLayout.shouldHideCompactForFullscreen {
            presentCompact(animated: true)
        } else {
            dismissCompletely(animated: true)
        }
    }

    private var dragOffset: CGFloat?

    private func movePanel(finished: Bool) {
        guard state.isExpanded, let p = panel, let display = NotchLayout.screen else { dragOffset = nil; return }
        let pointerX = NSEvent.mouseLocation.x
        let bounds = display.visibleFrame
        if finished {
            dragOffset = nil
            NotchLayout.anchor = .nearest(to: p.frame.midX, in: bounds)
            let target = NotchLayout.origin(for: p.frame.size, gap: NotchLayout.gap, on: display)
            NSAnimationContext.runAnimationGroup { context in
                context.duration = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion ? 0 : 0.14
                p.animator().setFrameOrigin(target)
            }
            suggestPanel.reposition()
            onLayoutChange?()
        } else {
            let offset = dragOffset ?? (pointerX - p.frame.minX)
            dragOffset = offset
            let x = max(bounds.minX, min(pointerX - offset, bounds.maxX - p.frame.width))
            p.setFrameOrigin(NSPoint(x: x.rounded(), y: p.frame.minY))
        }
    }

    public func reposition() {
        suggestPanel.reposition()
        guard let p = panel, p.isVisible else { return }
        if state.isExpanded {
            p.setFrame(NSRect(origin: NotchLayout.origin(for: NotchLayout.pillSize, gap: NotchLayout.gap), size: NotchLayout.pillSize), display: true)
        } else if PillIdleMode.stored == .compact && !NotchLayout.shouldHideCompactForFullscreen {
            let sz = hoveringCompact ? NotchLayout.compactHoverSize : NotchLayout.compactSize
            p.setFrame(NSRect(origin: NotchLayout.origin(for: sz, gap: NotchLayout.compactGap), size: sz), display: true)
        } else {
            dismissCompletely(animated: false)
        }
    }

    public func show() {
        presentationID += 1
        hideWork?.cancel(); hideWork = nil
        hadWork = false
        state.completed = false
        NotchLayout.activeScreenOverride = NotchLayout.invocationScreen

        let p = ensurePanel()
        let wasAlreadyOnScreen = p.isVisible
        let wasExpanded = state.isExpanded

        state.isExpanded = true
        state.focusTrigger += 1
        p.allowKey = true
        NotchLayout.pillExpanded = true
        NotchLayout.occupiedHeight = NotchLayout.pillSize.height
        onLayoutChange?()

        let targetFrame = NSRect(origin: NotchLayout.origin(for: NotchLayout.pillSize, gap: NotchLayout.gap), size: NotchLayout.pillSize)
        updateGlassAppearance(phase: viewModel.agentPhase, listening: viewModel.isListening)

        if !wasAlreadyOnScreen {
            // Start slightly smaller & closer to the notch so the expansion springs smoothly from top-center.
            let startSize = NSSize(width: NotchLayout.pillSize.width * 0.86, height: NotchLayout.pillSize.height * 0.84)
            let startOrigin = NotchLayout.origin(for: startSize, gap: max(0, NotchLayout.gap - 6))
            p.setFrame(NSRect(origin: startOrigin, size: startSize), display: false)
            p.alphaValue = 0
            p.makeKeyAndOrderFront(nil)
            animateFrame(p, to: targetFrame, cornerRadius: NotchLayout.pillSize.height / 2, alpha: 1, duration: 0.16)
        } else if !wasExpanded {
            p.makeKeyAndOrderFront(nil)
            animateFrame(p, to: targetFrame, cornerRadius: NotchLayout.pillSize.height / 2, alpha: 1, duration: 0.16)
        } else {
            p.setFrame(targetFrame, display: true)
            p.alphaValue = 1
            p.makeKeyAndOrderFront(nil)
        }
    }

    public func hide() {
        dragOffset = nil
        hideWork?.cancel(); hideWork = nil
        hideSuggestions()
        guard state.isExpanded, let p = panel else { return }
        state.isExpanded = false
        hoveringCompact = false
        p.allowKey = false
        p.resignKey()
        NotchLayout.pillExpanded = false
        onClosed?()

        if PillIdleMode.stored == .compact && !NotchLayout.shouldHideCompactForFullscreen {
            NotchLayout.activeScreenOverride = nil
            NotchLayout.occupiedHeight = NotchLayout.compactSize.height
            onLayoutChange?()
            updateGlassAppearance(phase: .idle, listening: false)
            let target = NSRect(origin: NotchLayout.origin(for: NotchLayout.compactSize, gap: NotchLayout.compactGap), size: NotchLayout.compactSize)
            let id = presentationID
            animateFrame(p, to: target, cornerRadius: NotchLayout.compactSize.height / 2, alpha: 0.84, duration: 0.16) { [weak self] in
                guard let self, !self.state.isExpanded, self.presentationID == id else { return }
                self.viewModel.inputText = ""
            }
        } else {
            NotchLayout.activeScreenOverride = nil
            dismissCompletely(animated: true, clearInput: true)
        }
    }

    /// A run began or ended. The oval stays open after a run, ready for the next command
    /// («теперь выбери модель…»); it folds only on Esc or the hotkey.
    public func phaseChanged(_ phase: AgentPhase) {
        updateGlassAppearance(phase: phase, listening: viewModel.isListening)
        guard state.isExpanded else { return }
        if phase != .idle { hideSuggestions() }
        switch phase {
        case .thinking, .acting, .awaitingConfirmation:
            hadWork = true
            state.completed = false
            hideWork?.cancel(); hideWork = nil
        case .listening:
            hideWork?.cancel(); hideWork = nil
        case .idle:
            guard hadWork else { return }
            hadWork = false
            state.completed = true
            // The command that ran leaves the field: the next one is typed into an empty line. A failed one stays to be fixed.
            if viewModel.uiState != .error, !viewModel.isListening, !viewModel.voiceSessionActive { viewModel.inputText = "" }
            hideWork?.cancel()
            // The check mark on the logo fades back to rest; the island itself stays open.
            let work = DispatchWorkItem { [weak self] in
                MainActor.assumeIsolated {
                    guard let self, self.viewModel.agentPhase == .idle else { return }
                    self.state.completed = false
                }
            }
            hideWork = work
            DispatchQueue.main.asyncAfter(deadline: .now() + 2.4, execute: work)
        }
    }

    // MARK: compact helpers

    private func presentCompact(animated: Bool) {
        NotchLayout.activeScreenOverride = nil
        let p = ensurePanel()
        p.allowKey = false
        state.isExpanded = false
        NotchLayout.pillExpanded = false
        let sz = hoveringCompact ? NotchLayout.compactHoverSize : NotchLayout.compactSize
        NotchLayout.occupiedHeight = sz.height
        onLayoutChange?()

        let frame = NSRect(origin: NotchLayout.origin(for: sz, gap: NotchLayout.compactGap), size: sz)
        let alpha: CGFloat = hoveringCompact ? 1.0 : 0.84
        updateGlassAppearance(phase: viewModel.agentPhase, listening: false)

        if !p.isVisible {
            p.setFrame(frame, display: false)
            setCornerRadius(sz.height / 2)
            p.alphaValue = animated ? 0 : alpha
            p.orderFrontRegardless()
            if animated {
                NSAnimationContext.runAnimationGroup { ctx in
                    ctx.duration = 0.22
                    ctx.timingFunction = CAMediaTimingFunction(controlPoints: 0.22, 1.0, 0.36, 1.0)
                    p.animator().alphaValue = alpha
                }
            }
        } else if animated {
            animateFrame(p, to: frame, cornerRadius: sz.height / 2, alpha: alpha, duration: 0.22)
        } else {
            p.setFrame(frame, display: true)
            setCornerRadius(sz.height / 2)
            p.alphaValue = alpha
        }
    }

    private func dismissCompletely(animated: Bool, clearInput: Bool = false) {
        NotchLayout.pillExpanded = false
        NotchLayout.occupiedHeight = 0
        onLayoutChange?()
        guard let p = panel, p.isVisible else {
            if clearInput { viewModel.inputText = "" }
            return
        }
        let id = presentationID
        if !animated {
            p.orderOut(nil)
            if clearInput { viewModel.inputText = "" }
            return
        }
        let endSize = NSSize(width: p.frame.width * 0.94, height: p.frame.height * 0.92)
        let endFrame = NSRect(origin: NotchLayout.origin(for: endSize, gap: max(0, NotchLayout.gap - 5)), size: endSize)
        NSAnimationContext.runAnimationGroup({ ctx in
            ctx.duration = 0.16
            ctx.timingFunction = CAMediaTimingFunction(name: .easeIn)
            p.animator().alphaValue = 0
            if !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion { p.animator().setFrame(endFrame, display: true) }
        }, completionHandler: { [weak self] in
            MainActor.assumeIsolated {
                guard let self, !self.state.isExpanded, self.presentationID == id else { return }
                p.orderOut(nil)
                if clearInput { self.viewModel.inputText = "" }
            }
        })
    }

    private func setCompactHover(_ hovering: Bool) {
        guard !state.isExpanded, hoveringCompact != hovering else { return }
        hoveringCompact = hovering
        presentCompact(animated: true)
    }

    // MARK: panel & glass building (created once)

    private func ensurePanel() -> PillWindow {
        if let panel { return panel }
        let initialSize = PillIdleMode.stored == .compact ? NotchLayout.compactSize : NotchLayout.pillSize
        let p = PillWindow(contentRect: NSRect(origin: .zero, size: initialSize),
                           styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        p.isOpaque = false
        p.backgroundColor = .clear
        p.hasShadow = true
        p.level = NSWindow.Level(rawValue: NSWindow.Level.screenSaver.rawValue + 2)
        p.collectionBehavior = [.canJoinAllSpaces, .stationary, .fullScreenAuxiliary, .ignoresCycle]
        p.isReleasedWhenClosed = false
        p.hidesOnDeactivate = false
        RecordingVisibility.register(p)
        p.onEscape = { [weak self] in self?.hide() }
        p.onToggleMic = { [weak self] in
            guard let self else { return }
            if self.viewModel.voiceSessionActive || self.viewModel.isListening ||
                self.viewModel.isStartingVoice || self.viewModel.agentPhase == .idle {
                self.onToggleMic?()
            }
        }

        let root = PillView(
            viewModel: viewModel,
            state: state,
            suggestions: suggestions,
            onMic: { [weak self] in self?.onToggleMic?() },
            onClose: { [weak self] in self?.hide() },
            onExpand: { [weak self] in
                if let cb = self?.onExpandFromIdle { cb() } else { self?.show() }
            },
            onCompactHover: { [weak self] hovering in self?.setCompactHover(hovering) },
            onDragPanel: { [weak self] finished in self?.movePanel(finished: finished) }
        )
        let host = NSHostingView(rootView: root)
        host.frame = NSRect(origin: .zero, size: initialSize)
        host.autoresizingMask = [.width, .height]

        let content: NSView
        if #available(macOS 26.0, *) {
            let glass = NSGlassEffectView(frame: NSRect(origin: .zero, size: initialSize))
            glass.style = .regular
            glass.cornerRadius = initialSize.height / 2
            if #available(macOS 27.0, *) { glass.effectIsInteractive = true }
            glass.contentView = host
            content = glass
        } else {
            let fx = NSVisualEffectView(frame: NSRect(origin: .zero, size: initialSize))
            fx.material = .hudWindow
            fx.blendingMode = .behindWindow
            fx.state = .active
            fx.wantsLayer = true
            fx.layer?.cornerRadius = initialSize.height / 2
            fx.layer?.cornerCurve = .continuous
            fx.layer?.masksToBounds = true
            fx.layer?.borderWidth = 0.5
            fx.layer?.borderColor = NSColor.white.withAlphaComponent(0.22).cgColor
            fx.addSubview(host)
            content = fx
        }
        p.contentView = content
        glassHolder = content
        panel = p
        return p
    }

    private func setCornerRadius(_ radius: CGFloat) {
        if #available(macOS 26.0, *), let glass = glassHolder as? NSGlassEffectView {
            glass.cornerRadius = radius
        } else {
            glassHolder?.layer?.cornerRadius = radius
        }
    }

    private func updateGlassAppearance(phase: AgentPhase, listening: Bool) {
        guard #available(macOS 26.0, *), let glass = glassHolder as? NSGlassEffectView else { return }
        let dark = (panel?.effectiveAppearance ?? NSApp.effectiveAppearance).bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        if listening || phase == .listening {
            glass.tintColor = dark
                ? NSColor(srgbRed: 0.25, green: 0.56, blue: 1.0, alpha: 0.18)
                : NSColor.systemBlue.withAlphaComponent(0.10)
        } else if phase == .awaitingConfirmation {
            glass.tintColor = NSColor.systemOrange.withAlphaComponent(dark ? 0.16 : 0.10)
        } else {
            glass.tintColor = nil
        }
    }

    private func animateFrame(_ p: NSPanel, to frame: NSRect, cornerRadius: CGFloat, alpha: CGFloat, duration: TimeInterval, completion: (@MainActor () -> Void)? = nil) {
        setCornerRadius(cornerRadius)
        NSAnimationContext.runAnimationGroup({ ctx in
            let reduced = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
            ctx.duration = reduced ? 0.2 : duration
            ctx.timingFunction = CAMediaTimingFunction(controlPoints: 0.22, 1.0, 0.36, 1.0)
            if reduced { p.setFrame(frame, display: true) } else { p.animator().setFrame(frame, display: true) }
            p.animator().alphaValue = alpha
        }, completionHandler: {
            if let completion { MainActor.assumeIsolated { completion() } }
        })
    }
}

// MARK: - SwiftUI content

struct PillView: View {
    @ObservedObject var viewModel: SkyDriveViewModel
    @ObservedObject var state: PillState
    @ObservedObject var suggestions: SuggestionModel
    let onMic: () -> Void
    let onClose: () -> Void
    let onExpand: () -> Void
    let onCompactHover: (Bool) -> Void
    var onDragPanel: (Bool) -> Void = { _ in }

    @Environment(\.colorScheme) private var colorScheme
    @FocusState private var focused: Bool

    private var busy: Bool {
        viewModel.agentPhase == .thinking || viewModel.agentPhase == .acting
            || viewModel.agentPhase == .awaitingConfirmation || viewModel.uiState == .running
    }

    private var editable: Bool {
        !busy && !(viewModel.isListening && !viewModel.interimTranscript.isEmpty)
    }

    private var canSubmit: Bool {
        !busy && !viewModel.isListening && !viewModel.inputText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    /// Return: a line picked with the arrows is taken (and run, unless it still waits for a value); otherwise the typed text runs.
    private func submit() {
        if let picked = suggestions.pick(orFirst: false) {
            viewModel.inputText = picked.text
            suggestions.clear()
            if picked.text.hasSuffix(" ") { return }
        }
        suggestions.clear()
        guard canSubmit else { return }
        viewModel.executeCurrentInput()
    }

    private var text: Binding<String> {
        Binding(
            get: { viewModel.isListening && !viewModel.interimTranscript.isEmpty ? viewModel.interimTranscript : viewModel.inputText },
            set: { viewModel.stopListeningIfActive(); viewModel.inputText = $0 }
        )
    }

    var body: some View {
        Group {
            if state.isExpanded {
                expandedBody
            } else {
                compactBody
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    /// Resting notch capsule (76×26): zero timers, zero continuous animations, ~0% CPU.
    private var compactBody: some View {
        Button(action: onExpand) {
            HStack(spacing: 8) {
                AgentOrb(mood: orbMood, reducedMotion: reducedMotion, size: 16)
                    .frame(width: 22, height: 22)
                if let end = viewModel.timerEnd {
                    // Only while a timer runs: one tick a second, nothing otherwise.
                    TimelineView(.periodic(from: .now, by: 1)) { context in
                        Text(TimerFormat.countdown(seconds: TimerFormat.remaining(until: end, now: context.date)))
                            .font(.system(size: 11, weight: .medium).monospacedDigit())
                            .foregroundStyle(Color.primary)
                            .lineLimit(1)
                            .minimumScaleFactor(0.7)
                    }
                    .accessibilityLabel("Таймер")
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Открыть SKYNT")
        .onHover { h in
            state.hoverCompact = h
            onCompactHover(h)
        }
    }

    @Environment(\.accessibilityReduceMotion) private var reducedMotion

    private var phaseLabel: String {
        if viewModel.agentPhase == .awaitingConfirmation { return "Нужно подтверждение" }
        if viewModel.agentPhase == .thinking { return viewModel.connectionSlow ? "Слабое соединение" : "Думаю" }
        if viewModel.agentPhase == .acting || viewModel.uiState == .running { return viewModel.stepCaption ?? "Выполняю" }
        if viewModel.isStartingVoice { return "Подготовка микрофона" }
        if viewModel.isListening { return "Слушаю" }
        if viewModel.uiState == .error { return "Не выполнено" }
        if state.completed && viewModel.traces.first?.status == .succeeded { return "Готово" }
        return "Готов к команде"
    }

    /// A voice call: on from the mic button until the mic button, through every command and question.
    private var inCall: Bool { viewModel.isListening || viewModel.voiceSessionActive }

    private var orbMood: AgentOrb.Mood {
        if viewModel.agentPhase == .awaitingConfirmation { return .waiting }
        if viewModel.uiState == .error { return .error }
        if busy {
            if viewModel.agentPhase == .thinking { return viewModel.connectionSlow ? .slow : .thinking }
            return .working
        }
        if viewModel.isStartingVoice || viewModel.isListening { return .listening }
        if state.completed && viewModel.traces.first?.status == .succeeded { return .done }
        return .idle
    }

    private var expandedBody: some View {
        HStack(spacing: 6) {
            AgentOrb(mood: orbMood, reducedMotion: reducedMotion, size: 22)
                .frame(width: 34, height: 34)
                .contentShape(Rectangle())
                .gesture(DragGesture(minimumDistance: 4, coordinateSpace: .global)
                    .onChanged { _ in onDragPanel(false) }
                    .onEnded { _ in onDragPanel(true) })
                .accessibilityLabel(phaseLabel)
                .help("Перетащите панель влево, по центру или вправо")

            if editable && !viewModel.isStartingVoice && !viewModel.isListening {
                TextField("Введите команду", text: text)
                    .textFieldStyle(.plain)
                    .font(.system(size: 14, weight: .regular))
                    .accessibilityLabel("Команда")
                    .focused($focused)
                    .onAppear { focused = true }
                    .onSubmit { submit() }
                    .onKeyPress(.downArrow) { suggestions.move(1) ? .handled : .ignored }
                    .onKeyPress(.upArrow) { suggestions.move(-1) ? .handled : .ignored }
                    .onKeyPress(characters: CharacterSet(charactersIn: "zZяЯ"), phases: .down) { press in
                        // ⌘Z with nothing typed is «отмени»; with text in the field it stays the field's own undo.
                        guard press.modifiers == .command, viewModel.inputText.isEmpty, viewModel.undoTitle != nil else { return .ignored }
                        viewModel.undoLast()
                        return .handled
                    }
                    .onKeyPress(.tab) {
                        guard let s = suggestions.pick(orFirst: true) else { return .ignored }
                        viewModel.inputText = s.text
                        return .handled
                    }
                    .onExitCommand(perform: onClose)
            } else {
                Text(viewModel.isListening && !viewModel.interimTranscript.isEmpty ? viewModel.interimTranscript : phaseLabel)
                    .font(.system(size: 14, weight: viewModel.isListening ? .regular : .medium))
                    .foregroundStyle(viewModel.isListening && !viewModel.interimTranscript.isEmpty ? Color.primary : Color.secondary)
                    .contentTransition(.opacity)
                    .animation(reducedMotion ? nil : .easeOut(duration: 0.18), value: phaseLabel)
                    .lineLimit(1).truncationMode(.tail)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }

            if busy && viewModel.stepTotal > 1 && viewModel.agentPhase == .acting {
                Text("\(min(viewModel.stepIndex + 1, viewModel.stepTotal))/\(viewModel.stepTotal)")
                    .font(.system(size: 13, weight: .medium).monospacedDigit())
                    .foregroundStyle(.secondary)
                    .accessibilityLabel("Шаг \(viewModel.stepIndex + 1) из \(viewModel.stepTotal)")
            }
            if busy && !viewModel.voiceSessionActive {
                // The orb already shows the work; the separate «Стоп» control stays visible throughout a run.
                // In a call the mic button stays: it is how the call ends.
                Color.clear.frame(width: 8, height: 34).accessibilityHidden(true)
            } else if canSubmit && !viewModel.isStartingVoice {
                Button(action: { viewModel.executeCurrentInput() }) {
                    Image(systemName: "arrow.up")
                        .font(.system(size: 12.5, weight: .bold))
                        .foregroundStyle(.white)
                        .frame(width: 26, height: 26)
                        .background(Circle().fill(Color.accentColor))
                        .frame(width: 34, height: 34)
                }
                .buttonStyle(.plain).accessibilityLabel("Выполнить команду")
                .transition(reducedMotion ? .opacity : .scale(scale: 0.6).combined(with: .opacity))
            } else {
                Button(action: onMic) {
                    Image(systemName: inCall ? "mic.fill" : "mic")
                        .font(.system(size: 13.5, weight: .semibold))
                        .foregroundStyle(inCall ? Color.white : Color.primary.opacity(0.85))
                        .frame(width: 26, height: 26)
                        .background(Circle().fill(inCall ? Color.accentColor : Color.primary.opacity(colorScheme == .dark ? 0.10 : 0.06)))
                        .frame(width: 34, height: 34).contentShape(Circle())
                }
                .disabled(viewModel.isStartingVoice).buttonStyle(.plain)
                .accessibilityLabel(inCall ? "Завершить разговор" : "Начать разговор")
                .help(inCall ? "Перейти к тексту (⌘D)" : "Включить микрофон (⌘D)")
            }
            Button(action: onClose) {
                Image(systemName: "xmark").font(.system(size: 11, weight: .medium))
                    .foregroundStyle(.secondary)
                    .frame(width: 22, height: 30).contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("Свернуть панель (Esc)")
            .accessibilityLabel("Свернуть панель")
        }
        .padding(.leading, 6).padding(.trailing, 10)
        .onChange(of: editable) { _, now in if now && state.isExpanded { focused = true } }
        .onChange(of: state.focusTrigger) { _, _ in focused = true }
        .onAppear { if state.isExpanded { focused = true } }
    }
}

/// The fluffy cursor from the logo (Resources/LogoMark.png, without the icon's background).
/// Without the bundle (swift run) the app icon stands in.
@MainActor
enum LogoMark {
    static let image: NSImage = {
        if let url = Bundle.main.url(forResource: "LogoMark", withExtension: "png"), let img = NSImage(contentsOf: url) { return img }
        return NSApp?.applicationIconImage ?? NSImage(systemSymbolName: "cursorarrow", accessibilityDescription: nil) ?? NSImage()
    }()
}

/// The agent itself: the fluffy cursor. How it moves says what it is doing.
/// Idle it sways now and then; listening it leans in and breathes; thinking it looks around; acting it pokes forward
/// like a click; waiting for «да» it tilts with a «?»; done it hops; an error shakes it. Reduce Motion keeps it still.
struct AgentOrb: View {
    enum Mood: Equatable { case idle, listening, thinking, working, slow, waiting, error, done }
    let mood: Mood
    let reducedMotion: Bool
    var size: CGFloat = 24

    @Environment(\.colorScheme) private var colorScheme

    /// One pose of the cursor. Its tip is the top-left corner, so a poke moves up-left.
    struct Pose: Equatable {
        var dx: CGFloat = 0, dy: CGFloat = 0, angle: Double = 0, sx: CGFloat = 1, sy: CGFloat = 1
        static let rest = Pose()
    }

    private struct Step: Equatable { let pose: Pose; let curve: String; let duration: Double; let delay: Double }

    /// The loop for each mood (the last step leads back to the first).
    private var steps: [Step] {
        switch mood {
        case .idle:
            return [Step(pose: .rest, curve: "ease", duration: 0.5, delay: 3.2),
                    Step(pose: Pose(angle: -7, sx: 1.02, sy: 0.98), curve: "ease", duration: 0.32, delay: 0),
                    Step(pose: Pose(angle: 5), curve: "ease", duration: 0.34, delay: 0)]
        case .listening:
            return [Step(pose: Pose(dy: 0.5, sx: 1.05, sy: 0.95), curve: "ease", duration: 0.55, delay: 0),
                    Step(pose: Pose(dy: -1, angle: -3, sx: 0.97, sy: 1.07), curve: "ease", duration: 0.55, delay: 0)]
        case .thinking:
            return [Step(pose: Pose(angle: -12), curve: "ease", duration: 0.42, delay: 0.1),
                    Step(pose: Pose(angle: 9, sx: 1.03), curve: "ease", duration: 0.42, delay: 0.1)]
        case .working, .slow:
            let slow = mood == .slow
            return [Step(pose: .rest, curve: "spring", duration: 0.3, delay: slow ? 0.5 : 0.18),
                    Step(pose: Pose(dx: -2.6, dy: -2.6, sx: 0.9, sy: 0.9), curve: "in", duration: slow ? 0.22 : 0.14, delay: 0)]
        case .waiting:
            return [Step(pose: Pose(angle: 14), curve: "spring", duration: 0.45, delay: 1.2),
                    Step(pose: Pose(angle: 8, sx: 1.04, sy: 0.96), curve: "ease", duration: 0.35, delay: 0)]
        case .done:
            return [Step(pose: .rest, curve: "spring", duration: 0.45, delay: 2.4),
                    Step(pose: Pose(dy: -5, sx: 0.94, sy: 1.08), curve: "out", duration: 0.18, delay: 0)]
        case .error:
            return [Step(pose: .rest, curve: "ease", duration: 0.1, delay: 2.4),
                    Step(pose: Pose(dx: -3, angle: -6), curve: "ease", duration: 0.07, delay: 0),
                    Step(pose: Pose(dx: 3, angle: 6), curve: "ease", duration: 0.07, delay: 0),
                    Step(pose: Pose(dx: -2, angle: -3), curve: "ease", duration: 0.07, delay: 0),
                    Step(pose: Pose(dx: 1.5), curve: "ease", duration: 0.07, delay: 0)]
        }
    }

    private func animation(for step: Step) -> Animation {
        let a: Animation
        switch step.curve {
        case "spring": a = .spring(response: step.duration, dampingFraction: 0.55)
        case "in": a = .easeIn(duration: step.duration)
        case "out": a = .easeOut(duration: step.duration)
        default: a = .easeInOut(duration: step.duration)
        }
        return step.delay > 0 ? a.delay(step.delay) : a
    }

    private var badge: (symbol: String, color: Color)? {
        switch mood {
        case .done: return ("checkmark", Color(red: 0.16, green: 0.72, blue: 0.42))
        case .error: return ("exclamationmark", Color(red: 0.90, green: 0.24, blue: 0.27))
        case .waiting: return ("questionmark", Color(nsColor: .systemOrange))
        default: return nil
        }
    }

    private var mark: some View {
        Image(nsImage: LogoMark.image)
            .resizable()
            .interpolation(.high)
            .aspectRatio(contentMode: .fit)
            .frame(width: size, height: size)
            // Black fur: on dark glass a soft light rim keeps its outline.
            .shadow(color: colorScheme == .dark ? .white.opacity(0.30) : .black.opacity(0.20),
                    radius: colorScheme == .dark ? 1.6 : 1.2, y: colorScheme == .dark ? 0 : 0.6)
    }

    private func posed(_ p: Pose) -> some View {
        mark
            .scaleEffect(x: p.sx, y: p.sy, anchor: .bottom)
            .rotationEffect(.degrees(p.angle), anchor: UnitPoint(x: 0.55, y: 0.65))
            .offset(x: p.dx, y: p.dy)
    }

    var body: some View {
        ZStack {
            if (mood == .working || mood == .slow) && !reducedMotion {
                SpinningRing(color: mood == .slow ? .systemOrange : .labelColor.withAlphaComponent(0.35))
                    .frame(width: size + 10, height: size + 10)
            }
            if reducedMotion {
                posed(.rest)
            } else {
                let s = steps
                PhaseAnimator(s) { step in
                    posed(step.pose)
                } animation: { step in
                    // The phase given is the one being moved to.
                    animation(for: step)
                }
                .id(mood)   // a new mood starts its own loop from rest
            }
        }
        .overlay(alignment: .bottomTrailing) {
            if let badge {
                Image(systemName: badge.symbol)
                    .font(.system(size: 7, weight: .black))
                    .foregroundStyle(.white)
                    .frame(width: 12, height: 12)
                    .background(Circle().fill(badge.color))
                    .overlay(Circle().strokeBorder(.white.opacity(0.85), lineWidth: 1))
                    .offset(x: 1, y: 1)
                    .transition(.scale(scale: 0.4).combined(with: .opacity))
            }
        }
        .animation(reducedMotion ? nil : .spring(response: 0.35, dampingFraction: 0.7), value: mood)
    }
}

/// Core Animation spinning ring (runs in render server, zero main-thread CPU, no @State macro needed on CLT).
private struct SpinningRing: NSViewRepresentable {
    let color: NSColor

    func makeNSView(context: Context) -> RingView {
        RingView(color: color)
    }

    func updateNSView(_ nsView: RingView, context: Context) {
        nsView.strokeColor = color
    }

    final class RingView: NSView {
        private let arc = CAShapeLayer()
        var strokeColor: NSColor { didSet { arc.strokeColor = strokeColor.cgColor } }

        init(color: NSColor) {
            self.strokeColor = color
            super.init(frame: NSRect(x: 0, y: 0, width: 15, height: 15))
            wantsLayer = true
            arc.fillColor = nil
            arc.strokeColor = color.cgColor
            arc.lineWidth = 2
            arc.lineCap = .round
            arc.strokeStart = 0.08
            arc.strokeEnd = 0.72
            layer?.addSublayer(arc)
        }

        @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

        override func layout() {
            super.layout()
            arc.frame = bounds
            arc.path = CGPath(ellipseIn: bounds.insetBy(dx: 1.5, dy: 1.5), transform: nil)
            if arc.animation(forKey: "spin") == nil {
                let r = CABasicAnimation(keyPath: "transform.rotation.z")
                r.fromValue = 0; r.toValue = -2 * Double.pi; r.duration = 0.85; r.repeatCount = .infinity
                arc.add(r, forKey: "spin")
            }
        }
    }
}


extension NSScreen {
    /// The number the system gives the display (stable while it stays connected).
    var displayID: CGDirectDisplayID? {
        (deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value
    }
}

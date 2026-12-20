import AppKit
import SwiftUI
import SkyDriveCore

/// Where things sit under the notch (or at the top centre of a display without one).
@MainActor
public enum NotchLayout {
    static let pillSize = NSSize(width: 404, height: 48)
    static let gap: CGFloat = 8
    static var pillVisible = false

    static var screen: NSScreen? {
        NSScreen.screens.first { $0.safeAreaInsets.top > 0 } ?? NSScreen.main ?? NSScreen.screens.first
    }

    /// The first free line under the menu bar.
    static var belowBarTop: CGFloat {
        guard let s = screen else { return 0 }
        return min(s.visibleFrame.maxY, s.frame.maxY - max(s.safeAreaInsets.top, 0))
    }

    static func pillOrigin() -> NSPoint {
        guard let s = screen else { return .zero }
        return NSPoint(x: s.frame.midX - pillSize.width / 2, y: belowBarTop - gap - pillSize.height)
    }

    /// Top edge of the cards: under the pill while it is there.
    static var cardTop: CGFloat { belowBarTop - gap - (pillVisible ? pillSize.height + gap : 0) }
}

/// The glass oval under the notch: a microphone and a text field, nothing else. The text field has no placeholder;
/// what is being said appears in it live. Return runs, Esc closes.
@MainActor
public final class NotchPill {
    public var onLayoutChange: (@MainActor () -> Void)?
    public var onToggleMic: (@MainActor () -> Void)?
    public var onClosed: (@MainActor () -> Void)?
    public private(set) var isVisible = false

    private let viewModel: SkyDriveViewModel
    private var panel: PillWindow?
    private var glassHolder: NSView?
    private var hideWork: DispatchWorkItem?
    private var hadWork = false
    private var presentationID = 0

    private final class PillWindow: NSPanel {
        var onEscape: (() -> Void)?
        override var canBecomeKey: Bool { true }
        override var canBecomeMain: Bool { false }
        override func cancelOperation(_ sender: Any?) { onEscape?() }
    }

    public init(viewModel: SkyDriveViewModel) { self.viewModel = viewModel }

    // MARK: show / hide

    public func toggle() { isVisible ? hide() : show() }

    public func reposition() {
        guard isVisible else { return }
        panel?.setFrameOrigin(NotchLayout.pillOrigin())
    }

    public func show() {
        presentationID += 1
        hideWork?.cancel(); hideWork = nil
        hadWork = false
        let p = panel ?? makePanel()
        panel = p
        rebuildContent(in: p)
        p.setFrame(NSRect(origin: NotchLayout.pillOrigin(), size: NotchLayout.pillSize), display: false)
        let wasVisible = isVisible
        isVisible = true
        NotchLayout.pillVisible = true
        onLayoutChange?()
        p.makeKeyAndOrderFront(nil)
        if !wasVisible { animateIn(p) } else { p.alphaValue = 1 }
    }

    public func hide() {
        hideWork?.cancel(); hideWork = nil
        guard isVisible, let p = panel else { return }
        isVisible = false
        let id = presentationID
        onClosed?()
        NotchLayout.pillVisible = false
        onLayoutChange?()
        NSAnimationContext.runAnimationGroup({ ctx in
            ctx.duration = 0.18
            p.animator().alphaValue = 0
        }, completionHandler: { [weak self] in
            MainActor.assumeIsolated {
                guard let self, !self.isVisible, self.presentationID == id else { return }
                p.orderOut(nil)
                self.viewModel.inputText = ""
            }
        })
        if let layer = p.contentView?.layer {
            let a = CABasicAnimation(keyPath: "transform.scale")
            a.fromValue = 1; a.toValue = 0.9; a.duration = 0.18
            layer.add(a, forKey: "out")
        }
    }

    /// A run began or ended: after one that ended, the oval folds away by itself.
    public func phaseChanged(_ phase: AgentPhase) {
        guard isVisible else { return }
        switch phase {
        case .thinking, .acting, .awaitingConfirmation:
            hadWork = true
            hideWork?.cancel(); hideWork = nil
        case .listening:
            hideWork?.cancel(); hideWork = nil
        case .idle:
            guard hadWork else { return }
            hideWork?.cancel()
            let work = DispatchWorkItem { [weak self] in
                MainActor.assumeIsolated {
                    guard let self, !self.viewModel.isListening, !self.viewModel.isStartingVoice,
                          self.viewModel.agentPhase == .idle, self.viewModel.uiState != .running else { return }
                    self.hide()
                }
            }
            hideWork = work
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.0, execute: work)
        }
    }

    // MARK: building

    private func makePanel() -> PillWindow {
        let p = PillWindow(contentRect: NSRect(origin: .zero, size: NotchLayout.pillSize), styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        p.isOpaque = false
        p.backgroundColor = .clear
        p.hasShadow = true
        p.level = NSWindow.Level(rawValue: NSWindow.Level.mainMenu.rawValue + 2)
        p.collectionBehavior = [.canJoinAllSpaces, .stationary, .fullScreenAuxiliary, .ignoresCycle]
        p.isReleasedWhenClosed = false
        p.hidesOnDeactivate = false
        p.sharingType = .none
        p.onEscape = { [weak self] in self?.hide() }
        return p
    }

    /// A fresh SwiftUI tree on every show: the field takes focus the moment it appears.
    private func rebuildContent(in p: PillWindow) {
        let size = NotchLayout.pillSize
        let host = NSHostingView(rootView: PillView(viewModel: viewModel, onMic: { [weak self] in self?.onToggleMic?() }, onClose: { [weak self] in self?.hide() }))
        host.frame = NSRect(origin: .zero, size: size)
        host.autoresizingMask = [.width, .height]
        let content: NSView
        if #available(macOS 26.0, *) {
            let glass = NSGlassEffectView(frame: NSRect(origin: .zero, size: size))
            glass.cornerRadius = size.height / 2
            glass.contentView = host
            content = glass
        } else {
            let fx = NSVisualEffectView(frame: NSRect(origin: .zero, size: size))
            fx.material = .hudWindow
            fx.blendingMode = .behindWindow
            fx.state = .active
            fx.wantsLayer = true
            fx.layer?.cornerRadius = size.height / 2
            fx.layer?.masksToBounds = true
            fx.addSubview(host)
            content = fx
        }
        p.contentView = content
        glassHolder = content
    }

    private func animateIn(_ p: NSPanel) {
        p.alphaValue = 0
        NSAnimationContext.runAnimationGroup { $0.duration = 0.16; p.animator().alphaValue = 1 }
        guard let layer = p.contentView?.layer else { return }
        let scale = CASpringAnimation(keyPath: "transform.scale")
        scale.fromValue = 0.72; scale.toValue = 1
        scale.damping = 15; scale.stiffness = 260; scale.mass = 0.9
        scale.duration = scale.settlingDuration
        let slide = CASpringAnimation(keyPath: "transform.translation.y")
        slide.fromValue = 14; slide.toValue = 0
        slide.damping = 16; slide.stiffness = 260; slide.mass = 0.9
        slide.duration = slide.settlingDuration
        let g = CAAnimationGroup()
        g.animations = [scale, slide]
        g.duration = max(scale.duration, slide.duration)
        layer.add(g, forKey: "in")
    }
}

// MARK: - content

struct PillView: View {
    @ObservedObject var viewModel: SkyDriveViewModel
    let onMic: () -> Void
    let onClose: () -> Void
    @FocusState private var focused: Bool

    private var busy: Bool { viewModel.agentPhase == .thinking || viewModel.agentPhase == .acting || viewModel.agentPhase == .awaitingConfirmation || viewModel.uiState == .running }

    private var editable: Bool { !busy && !(viewModel.isListening && !viewModel.interimTranscript.isEmpty) }

    private var text: Binding<String> {
        Binding(
            get: { viewModel.isListening && !viewModel.interimTranscript.isEmpty ? viewModel.interimTranscript : viewModel.inputText },
            set: { viewModel.stopListeningIfActive(); viewModel.inputText = $0 }
        )
    }

    var body: some View {
        HStack(spacing: 10) {
            Button(action: onMic) { leading }
                .buttonStyle(.plain)
                .frame(width: 32, height: 32)
                .contentShape(Rectangle())
            if editable {
                TextField("", text: text)
                    .textFieldStyle(.plain)
                    .font(.system(size: 16, weight: .regular))
                    .focused($focused)
                    .onSubmit { viewModel.executeCurrentInput() }
                    .onExitCommand(perform: onClose)
            } else {
                // While it listens or works, the words are shown, not edited (the live text has no selection to flicker).
                Text(text.wrappedValue)
                    .font(.system(size: 16, weight: .regular))
                    .lineLimit(1)
                    .truncationMode(.head)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            if busy {
                Button(action: { viewModel.stopExecution() }) {
                    Image(systemName: "stop.fill").font(.system(size: 11, weight: .semibold)).foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .frame(width: 26, height: 26)
                .contentShape(Rectangle())
                .transition(.opacity)
            }
        }
        .padding(.horizontal, 14)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .animation(.easeOut(duration: 0.15), value: busy)
        .onChange(of: editable) { _, now in if now { focused = true } }
        .onAppear {
            focused = true
            DispatchQueue.main.async { focused = true }
        }
    }

    @ViewBuilder private var leading: some View {
        if busy || viewModel.isStartingVoice {
            ProgressView().controlSize(.small).frame(width: 20, height: 20)
        } else if viewModel.isListening {
            Image(systemName: "waveform")
                .font(.system(size: 17, weight: .semibold))
                .foregroundStyle(Color.accentColor)
                .symbolEffect(.variableColor.iterative.reversing, isActive: true)
        } else {
            Image(systemName: "mic.fill")
                .font(.system(size: 16, weight: .medium))
                .foregroundStyle(.secondary)
        }
    }
}

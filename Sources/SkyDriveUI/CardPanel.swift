import AppKit
import SkyDriveCore

/// One small glass card under the notch. It asks («Да» / «Нет»), says a permission is missing, shows a reply or a dry-run plan.
/// Return is «Да», Esc is «Нет»; Return in the first moments after it appears is ignored, so a key typed for another app cannot confirm anything.
@MainActor
final class CardPanel {
    enum Kind { case question, permission, note }

    var onAnswer: (@MainActor (Bool) -> Void)?
    var onOpenPermission: (@MainActor (String) -> Void)?

    private var panel: CardWindow?
    private var kind: Kind = .note
    private var armedAt = Date.distantFuture
    private var hideWork: DispatchWorkItem?
    private var permissionTitle = ""
    private var presentationID = 0
    private(set) var isShowingQuestion = false

    private final class CardWindow: NSPanel {
        override var canBecomeKey: Bool { true }
        override var canBecomeMain: Bool { false }
    }

    // MARK: kinds

    func showQuestion(_ r: ConfirmationRequest) {
        var lines = [r.action]
        if let who = r.recipient, !who.isEmpty { lines.append(who) }
        if let d = r.detail, !d.isEmpty { lines.append(d) }
        lines.append(contentsOf: r.items.prefix(5))
        present(kind: .question, lines: lines, primary: "Да", secondary: "Нет", autoHide: nil)
    }

    func showPermission(title: String, reason: String) {
        permissionTitle = title
        present(kind: .permission, lines: [title, reason], primary: "Открыть", secondary: "Позже", autoHide: 12)
    }

    func showNote(_ lines: [String], seconds: TimeInterval) {
        guard !isShowingQuestion, !(kind == .permission && hideWork != nil) else { return }          // a question is never covered by a reply
        present(kind: .note, lines: lines, primary: nil, secondary: nil, autoHide: seconds)
    }

    /// The question was answered somewhere else (voice): the card goes away without answering again.
    func dismiss() {
        hideWork?.cancel(); hideWork = nil
        isShowingQuestion = false
        guard let p = panel, p.isVisible else { return }
        let id = presentationID
        NSAnimationContext.runAnimationGroup({ $0.duration = 0.16; p.animator().alphaValue = 0 }, completionHandler: {
            MainActor.assumeIsolated { if self.presentationID == id { p.orderOut(nil) } }
        })
    }

    // MARK: building

    private func present(kind: Kind, lines: [String], primary: String?, secondary: String?, autoHide: TimeInterval?) {
        hideWork?.cancel(); hideWork = nil
        presentationID += 1
        self.kind = kind
        isShowingQuestion = kind == .question
        armedAt = Date().addingTimeInterval(0.45)

        let width = Self.width
        let stack = buildStack(lines: lines, primary: primary, secondary: secondary)
        stack.widthAnchor.constraint(equalToConstant: width).isActive = true
        stack.layoutSubtreeIfNeeded()
        let size = NSSize(width: width, height: max(48, stack.fittingSize.height))
        stack.frame = NSRect(origin: .zero, size: size)

        let p = panel ?? makeWindow()
        panel = p
        let radius: CGFloat = 22
        let content: NSView
        if #available(macOS 26.0, *) {
            let glass = NSGlassEffectView(frame: NSRect(origin: .zero, size: size))
            glass.cornerRadius = radius
            glass.contentView = stack
            content = glass
        } else {
            let fx = NSVisualEffectView(frame: NSRect(origin: .zero, size: size))
            fx.material = .hudWindow
            fx.blendingMode = .behindWindow
            fx.state = .active
            fx.wantsLayer = true
            fx.layer?.cornerRadius = radius
            fx.layer?.masksToBounds = true
            fx.addSubview(stack)
            content = fx
        }
        p.contentView = content
        p.setContentSize(size)
        place(p)
        let wasHidden = !p.isVisible
        if wasHidden { p.alphaValue = 0 }
        if kind == .question { p.makeKeyAndOrderFront(nil) } else { p.orderFrontRegardless() }
        NSAnimationContext.runAnimationGroup { $0.duration = 0.2; p.animator().alphaValue = 1 }

        if let autoHide {
            let work = DispatchWorkItem { [weak self] in MainActor.assumeIsolated { self?.dismiss() } }
            hideWork = work
            DispatchQueue.main.asyncAfter(deadline: .now() + autoHide, execute: work)
        }
    }

    static let width: CGFloat = 340

    /// The card's content (also used to draw the frames in docs/ui).
    func buildStack(lines: [String], primary: String?, secondary: String?) -> NSStackView {
        let width = Self.width
        let stack = NSStackView()
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 4
        stack.edgeInsets = NSEdgeInsets(top: 14, left: 18, bottom: 14, right: 18)

        for (i, text) in lines.enumerated() {
            let l = NSTextField(wrappingLabelWithString: text)
            l.font = i == 0 ? .systemFont(ofSize: 14, weight: .semibold) : .systemFont(ofSize: 13, weight: .regular)
            l.textColor = i == 0 ? .labelColor : .secondaryLabelColor
            l.maximumNumberOfLines = 3
            l.preferredMaxLayoutWidth = width - 36
            l.isSelectable = false
            stack.addArrangedSubview(l)
        }
        if let primary {
            let row = NSStackView()
            row.orientation = .horizontal
            row.spacing = 8
            row.alignment = .centerY
            let spacer = NSView()
            spacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
            let no = button(secondary ?? "", action: #selector(pressedSecondary))
            no.keyEquivalent = "\u{1b}"
            let yes = button(primary, action: #selector(pressedPrimary))
            yes.keyEquivalent = "\r"
            if #unavailable(macOS 26.0) { yes.bezelColor = .controlAccentColor }
            row.addArrangedSubview(spacer)
            row.addArrangedSubview(no)
            row.addArrangedSubview(yes)
            stack.setCustomSpacing(10, after: stack.arrangedSubviews.last ?? row)
            stack.addArrangedSubview(row)
            row.widthAnchor.constraint(equalToConstant: width - 36).isActive = true
        }
        return stack
    }

    private func makeWindow() -> CardWindow {
        let p = CardWindow(contentRect: NSRect(x: 0, y: 0, width: 340, height: 80), styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        p.isOpaque = false
        p.backgroundColor = .clear
        p.hasShadow = true
        p.level = NSWindow.Level(rawValue: NSWindow.Level.screenSaver.rawValue + 2)
        p.collectionBehavior = [.canJoinAllSpaces, .stationary, .fullScreenAuxiliary, .ignoresCycle]
        p.isReleasedWhenClosed = false
        p.hidesOnDeactivate = false
        p.sharingType = .none
        return p
    }

    private func button(_ title: String, action: Selector) -> NSButton {
        let b = NSButton(title: title, target: self, action: action)
        if #available(macOS 26.0, *) { b.bezelStyle = .glass } else { b.bezelStyle = .rounded }
        b.controlSize = .large
        return b
    }

    /// Under the notch of the built-in display (under the oval while it is there); on a display without a notch, at the top centre.
    private func place(_ p: NSPanel, animated: Bool = false) {
        guard let s = NotchLayout.screen else { return }
        let origin = NSPoint(x: s.frame.midX - p.frame.width / 2, y: NotchLayout.cardTop - p.frame.height)
        if animated { p.animator().setFrameOrigin(origin) } else { p.setFrameOrigin(origin) }
    }

    /// The oval came or went: the card slides to its new place.
    func reposition() {
        guard let p = panel, p.isVisible else { return }
        NSAnimationContext.runAnimationGroup { $0.duration = 0.22; self.place(p, animated: true) }
    }

    // MARK: answers

    private var keyboardWithinGrace: Bool {
        (NSApp.currentEvent?.type == .keyDown) && Date() < armedAt
    }

    @objc private func pressedPrimary() {
        if keyboardWithinGrace { return }
        switch kind {
        case .question:
            finishQuestion(yes: true)
        case .permission:
            let t = permissionTitle
            dismiss()
            onOpenPermission?(t)
        case .note:
            dismiss()
        }
    }

    @objc private func pressedSecondary() {
        switch kind {
        case .question: finishQuestion(yes: false)
        default: dismiss()
        }
    }

    private func finishQuestion(yes: Bool) {
        isShowingQuestion = false
        dismiss()
        onAnswer?(yes)
    }
}

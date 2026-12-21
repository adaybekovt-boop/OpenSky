import AppKit
import QuartzCore
import SkyDriveCore
import SwiftUI

/// The items of a list the person has unticked. Lives as long as the card panel, so expanding the list keeps the ticks.
@MainActor
final class CardSelection: ObservableObject {
    @Published var unticked: Set<Int> = []
    func toggle(_ index: Int) { if unticked.contains(index) { unticked.remove(index) } else { unticked.insert(index) } }
    func selectedCount(of total: Int) -> Int { max(0, total - unticked.filter { $0 < total }.count) }
}

/// Glass card under the notch island: asks («Да» / «Нет»), shows a missing permission, a reply or a dry-run plan.
/// Return = primary, Esc = secondary. Return within the first 0.45 s is ignored so stray typing cannot confirm.
@MainActor
final class CardPanel {
    enum Kind { case question, permission, note, undo }

    var onAnswer: (@MainActor (Bool) -> Void)?
    var onOpenPermission: (@MainActor (String) -> Void)?
    /// The ticks of a list changed (positions of the unticked items): the answer, by whatever channel, covers what is ticked.
    var onSelectionChanged: (@MainActor (Set<Int>) -> Void)?
    let selection = CardSelection()
    var unticked: Set<Int> { selection.unticked }
    /// «Отменить» pressed on the card that follows a reversible command.
    var onUndo: (@MainActor () -> Void)?

    static let width: CGFloat = 432
    static let minNoteWidth: CGFloat = 180

    private var panel: CardWindow?
    private var kind: Kind = .note
    private var armedAt = Date.distantFuture
    private var hideWork: DispatchWorkItem?
    private var question: ConfirmationRequest?
    private var permissionTitle = ""
    private var presentationID = 0
    private var undoShownAt = Date.distantPast
    private var lastStreamed = Date.distantPast
    private(set) var isShowingQuestion = false

    private final class CardWindow: NSPanel {
        var onReturn: (() -> Void)?
        var onEscape: (() -> Void)?
        override var canBecomeKey: Bool { true }
        override var canBecomeMain: Bool { false }
        override func cancelOperation(_ sender: Any?) { onEscape?() }
        override func keyDown(with event: NSEvent) {
            if event.keyCode == 36 || event.keyCode == 76 { onReturn?(); return }
            if event.keyCode == 53 { onEscape?(); return }
            super.keyDown(with: event)
        }
    }

    // MARK: kinds

    func showQuestion(_ r: ConfirmationRequest, expanded: Bool = false, fresh: Bool = true) {
        question = r
        if fresh, !selection.unticked.isEmpty || r.selectable { selection.unticked = []; onSelectionChanged?([]) }
        var lines = [r.action]
        if let who = r.recipient, !who.isEmpty { lines.append(who) }
        if let d = r.detail, !d.isEmpty { lines.append(d) }
        let first = r.action.split(whereSeparator: { $0.isWhitespace || $0 == ":" }).first.map(String.init) ?? ""
        let verbs = ["Закрыть", "Удалить", "Отправить", "Открыть", "Показать", "Переместить", "Сохранить", "Запомнить", "Заменить"]
        present(kind: .question, lines: lines, primary: verbs.contains(first) ? first : "Подтвердить",
                secondary: "Отмена", autoHide: nil, items: r.items, expanded: expanded, selectable: r.selectable, action: r.action)
    }

    func showPermission(title: String, reason: String) {
        guard !isShowingQuestion else { return }
        permissionTitle = title
        present(kind: .permission, lines: [title, reason], primary: "Открыть настройки", secondary: "Не сейчас", autoHide: 12)
    }

    /// After a command that can be taken back: what was done, and a button to undo it. The words of that command's own
    /// reply arrive a moment later and would only repeat it, so they do not replace the card.
    func showUndo(_ title: String, seconds: TimeInterval = 6) {
        guard !isShowingQuestion, !(kind == .permission && hideWork != nil) else { return }
        undoShownAt = Date()
        present(kind: .undo, lines: [title], primary: "Отменить", secondary: nil, autoHide: seconds)
    }

    /// The command can no longer be taken back (the card stays if it is something else).
    func dismissUndo() {
        if kind == .undo, panel?.isVisible == true { dismiss() }
    }

    /// The answer being written: the note grows in place, at most ten times a second. The whole reply replaces it right after.
    func showStreaming(_ text: String) {
        guard !text.isEmpty, Date().timeIntervalSince(lastStreamed) >= 0.1 else { return }
        lastStreamed = Date()
        showNote([text], seconds: 30)
    }

    func showNote(_ lines: [String], seconds: TimeInterval) {
        guard !isShowingQuestion, !(kind == .permission && hideWork != nil) else { return }
        if kind == .undo, hideWork != nil, Date().timeIntervalSince(undoShownAt) < 1.5 { return }
        present(kind: .note, lines: lines, primary: nil, secondary: nil, autoHide: seconds)
    }

    /// Only a plain note goes (the answer being written); a question, a permission or «Отменить» stays.
    func dismissNote() { if kind == .note, panel?.isVisible == true { dismiss() } }

    func dismiss() {
        hideWork?.cancel(); hideWork = nil
        isShowingQuestion = false
        question = nil
        guard let p = panel, p.isVisible else { return }
        let id = presentationID
        var endOrigin = p.frame.origin
        endOrigin.y += 6
        NSAnimationContext.runAnimationGroup({ ctx in
            ctx.duration = 0.16
            ctx.timingFunction = CAMediaTimingFunction(name: .easeIn)
            p.animator().alphaValue = 0
            if !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion { p.animator().setFrameOrigin(endOrigin) }
        }, completionHandler: { [weak self] in
            MainActor.assumeIsolated { if self?.presentationID == id { p.orderOut(nil) } }
        })
    }

    // MARK: building

    private func present(kind: Kind, lines: [String], primary: String?, secondary: String?, autoHide: TimeInterval?, items: [String] = [], expanded: Bool = false, selectable: Bool = false, action: String = "") {
        hideWork?.cancel(); hideWork = nil
        presentationID += 1
        self.kind = kind
        isShowingQuestion = kind == .question
        armedAt = Date().addingTimeInterval(0.45)

        let targetWidth = preferredWidth(kind: kind, lines: lines)
        let id = presentationID
        let host = makeContentView(kind: kind, lines: lines, primary: primary, secondary: secondary, width: targetWidth, items: items, expanded: expanded, selectable: selectable, action: action, onToggle: { [weak self] in
            guard let self, self.presentationID == id, let request = self.question, self.isShowingQuestion else { return }
            self.showQuestion(request, expanded: !expanded, fresh: false)
        })
        let size = measuredSize(for: host, width: targetWidth)
        host.frame = NSRect(origin: .zero, size: size)

        let radius: CGFloat = 24
        let p = panel ?? makeWindow()
        panel = p
        let content: NSView
        if #available(macOS 26.0, *) {
            let glass = NSGlassEffectView(frame: NSRect(origin: .zero, size: size))
            glass.style = .regular
            glass.cornerRadius = radius
            if #available(macOS 27.0, *) { glass.effectIsInteractive = primary != nil }
            glass.contentView = host
            content = glass
        } else {
            let fx = NSVisualEffectView(frame: NSRect(origin: .zero, size: size))
            fx.material = .hudWindow
            fx.blendingMode = .behindWindow
            fx.state = .active
            fx.wantsLayer = true
            fx.layer?.cornerRadius = radius
            fx.layer?.cornerCurve = .continuous
            fx.layer?.masksToBounds = true
            fx.layer?.borderWidth = 0.5
            fx.layer?.borderColor = NSColor.white.withAlphaComponent(0.22).cgColor
            fx.addSubview(host)
            content = fx
        }
        p.contentView = content
        p.setContentSize(size)

        let wasHidden = !p.isVisible
        let destOrigin = origin(for: size)
        if wasHidden {
            p.setFrameOrigin(NSWorkspace.shared.accessibilityDisplayShouldReduceMotion ? destOrigin : NSPoint(x: destOrigin.x, y: destOrigin.y + 8))
            p.alphaValue = 0
        } else {
            p.setFrameOrigin(destOrigin)
        }
        if kind == .question { p.makeKeyAndOrderFront(nil) } else { p.orderFrontRegardless() }
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0.24
            ctx.timingFunction = CAMediaTimingFunction(controlPoints: 0.22, 1.0, 0.36, 1.0)
            p.animator().alphaValue = 1
            p.animator().setFrameOrigin(destOrigin)
        }

        if let autoHide {
            let work = DispatchWorkItem { [weak self] in MainActor.assumeIsolated { self?.dismiss() } }
            hideWork = work
            DispatchQueue.main.asyncAfter(deadline: .now() + autoHide, execute: work)
        }
    }

    func preferredWidth(kind: Kind, lines: [String]) -> CGFloat {
        Self.width
    }

    func makeContentView(kind: Kind, lines: [String], primary: String?, secondary: String?, width: CGFloat, items: [String] = [], expanded: Bool = false, selectable: Bool = false, action: String = "", onToggle: @escaping () -> Void = {}) -> NSView {
        let view = CardContentView(
            kind: kind,
            lines: lines,
            primary: primary,
            secondary: secondary,
            width: width, items: items, expanded: expanded, onToggle: onToggle,
            selectable: selectable, actionText: action, selection: selection,
            onTick: { [weak self] index in
                guard let self else { return }
                self.selection.toggle(index)
                self.onSelectionChanged?(self.selection.unticked)
            },
            onPrimary: { [weak self] in self?.handlePrimary(fromKeyboard: false) },
            onSecondary: { [weak self] in self?.handleSecondary() }
        )
        let host = NSHostingView(rootView: view)
        host.frame = NSRect(x: 0, y: 0, width: width, height: 10)
        return host
    }

    func measuredSize(for host: NSView, width: CGFloat) -> NSSize {
        host.frame = NSRect(x: 0, y: 0, width: width, height: 10)
        host.layoutSubtreeIfNeeded()
        return NSSize(width: width, height: max(44, ceil(host.fittingSize.height)))
    }

    private func makeWindow() -> CardWindow {
        let p = CardWindow(contentRect: NSRect(x: 0, y: 0, width: Self.width, height: 80),
                           styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        p.isOpaque = false
        p.backgroundColor = .clear
        p.hasShadow = true
        p.level = NSWindow.Level(rawValue: NSWindow.Level.screenSaver.rawValue + 2)
        p.collectionBehavior = [.canJoinAllSpaces, .stationary, .fullScreenAuxiliary, .ignoresCycle]
        p.isReleasedWhenClosed = false
        p.hidesOnDeactivate = false
        RecordingVisibility.register(p)
        p.onReturn = { [weak self] in self?.handlePrimary(fromKeyboard: true) }
        p.onEscape = { [weak self] in self?.handleSecondary() }
        return p
    }

    private func origin(for size: NSSize) -> NSPoint {
        guard let s = NotchLayout.screen else { return .zero }
        return NSPoint(x: NotchLayout.anchor.originX(width: size.width, in: s.visibleFrame), y: round(NotchLayout.cardTop - size.height))
    }

    func reposition() {
        guard let p = panel, p.isVisible else { return }
        let target = origin(for: p.frame.size)
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0.24
            ctx.timingFunction = CAMediaTimingFunction(controlPoints: 0.22, 1.0, 0.36, 1.0)
            if NSWorkspace.shared.accessibilityDisplayShouldReduceMotion { p.setFrameOrigin(target) } else { p.animator().setFrameOrigin(target) }
        }
    }

    // MARK: answers

    private func handlePrimary(fromKeyboard: Bool) {
        if fromKeyboard && Date() < armedAt { return }
        switch kind {
        case .question:
            // A list with every item unticked is not a «да» to anything.
            if let q = question, q.selectable, selection.selectedCount(of: q.items.count) == 0 { return }
            finishQuestion(yes: true)
        case .permission:
            let t = permissionTitle
            dismiss()
            onOpenPermission?(t)
        case .note:
            dismiss()
        case .undo:
            // Only a click undoes: Return after a command must not take it back by accident.
            if fromKeyboard { return }
            dismiss()
            onUndo?()
        }
    }

    private func handleSecondary() {
        switch kind {
        case .question: finishQuestion(yes: false)
        default: dismiss()
        }
    }

    private func finishQuestion(yes: Bool) {
        guard isShowingQuestion else { return }
        isShowingQuestion = false
        dismiss()
        onAnswer?(yes)
    }
}

// MARK: - SwiftUI card content

private struct CardContentView: View {
    let kind: CardPanel.Kind
    let lines: [String]
    let primary: String?
    let secondary: String?
    let width: CGFloat
    let items: [String]
    let expanded: Bool
    let onToggle: () -> Void
    let selectable: Bool
    let actionText: String
    @ObservedObject var selection: CardSelection
    let onTick: (Int) -> Void
    let onPrimary: () -> Void
    let onSecondary: () -> Void

    @Environment(\.colorScheme) private var colorScheme

    private var isSingleLineNote: Bool { kind == .note && primary == nil && lines.count == 1 }

    var body: some View {
        if kind == .undo { undoBody } else { regularBody }
    }

    /// One quiet line: what was done, and the way back.
    private var undoBody: some View {
        HStack(spacing: 10) {
            Image(systemName: "checkmark.circle.fill")
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(Color.green)
            Text(lines.first ?? "")
                .font(.system(size: 14, weight: .medium))
                .lineLimit(2)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 8)
            CardPillButton(title: primary ?? "Отменить", prominent: false, action: onPrimary)
        }
        .padding(.vertical, 12)
        .padding(.horizontal, 18)
        .frame(width: width, alignment: .leading)
    }

    private var regularBody: some View {
        VStack(alignment: isSingleLineNote ? .center : .leading, spacing: 0) {
            if let first = lines.first {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    if kind == .question {
                        Image(systemName: "exclamationmark.circle.fill")
                            .font(.system(size: 14, weight: .semibold))
                            .foregroundStyle(Color(nsColor: .systemOrange))
                    } else if kind == .permission {
                        Image(systemName: "lock.shield.fill")
                            .font(.system(size: 14, weight: .semibold))
                            .foregroundStyle(Color.accentColor)
                    }
                    Text(first)
                        .font(.system(size: 14.5, weight: .semibold))
                        .foregroundStyle(.primary)
                        .lineLimit(3)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }

            if lines.count > 1 {
                VStack(alignment: .leading, spacing: 3) {
                    ForEach(Array(lines.dropFirst().enumerated()), id: \.offset) { _, line in
                        Text(line)
                            .font(.system(size: 13, weight: .regular))
                            .foregroundStyle(.secondary)
                            .lineLimit(2)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .padding(.top, 5)
                .padding(.leading, (kind == .question || kind == .permission) ? 22 : 0)
            }

            if !items.isEmpty {
                let count = expanded ? items.count : min(items.count, 5)
                let selected = selection.selectedCount(of: items.count)
                Text(selectable ? "Выбрано: \(selected) из \(items.count)" : "Объектов: \(items.count)").font(.caption).foregroundStyle(.secondary).padding(.top, 10)
                ScrollView(.vertical) {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        ForEach(0..<count, id: \.self) { index in
                            let title = items[index].isEmpty ? "(без названия)" : items[index]
                            let ticked = !selection.unticked.contains(index)
                            if selectable {
                                Button { onTick(index) } label: {
                                    HStack(spacing: 8) {
                                        Image(systemName: ticked ? "checkmark.square.fill" : "square")
                                            .foregroundStyle(ticked ? Color.accentColor : Color.secondary)
                                        Text(title).lineLimit(1).truncationMode(.middle).opacity(ticked ? 1 : 0.5)
                                    }
                                    .font(.system(size: 12, design: .monospaced)).frame(height: 32).contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)
                                .help(title)
                                .accessibilityLabel("\(index + 1) из \(items.count): \(title)")
                                .accessibilityValue(ticked ? "выбрано" : "не выбрано")
                            } else {
                                HStack(spacing: 8) {
                                    Text("\(index + 1)").monospacedDigit().foregroundStyle(.secondary)
                                    Text(title).lineLimit(1).truncationMode(.middle)
                                }
                                .font(.system(size: 12, design: .monospaced)).frame(height: 32)
                                .help(title).accessibilityElement(children: .ignore)
                                .accessibilityLabel("\(index + 1) из \(items.count): \(title)")
                            }
                        }
                    }
                }
                .frame(height: min(CGFloat(count) * 32, expanded ? 224 : 160))
                if items.count > 5 {
                    Button(expanded ? "Свернуть" : "Ещё \(items.count - 5)", action: onToggle)
                        .buttonStyle(.link).padding(.top, 5)
                }
            }

            if let primary {
                HStack(spacing: 8) {
                    Spacer(minLength: 0)
                    if let secondary, !secondary.isEmpty {
                        CardPillButton(title: secondary, prominent: false, action: onSecondary)
                    }
                    CardPillButton(title: selectable ? ConfirmationLabels.primary(action: actionText, selected: selection.selectedCount(of: items.count), total: items.count) : primary,
                                   prominent: true, disabled: selectable && selection.selectedCount(of: items.count) == 0, action: onPrimary)
                }
                .padding(.top, 14)
            }
        }
        .padding(.top, isSingleLineNote ? 12 : 16)
        .padding(.bottom, isSingleLineNote ? 12 : 14)
        .padding(.horizontal, 18)
        .frame(width: width, alignment: isSingleLineNote ? .center : .leading)
        .frame(minHeight: kind == .permission ? 120 : (kind == .note ? 72 : 0))
    }
}

@MainActor
private final class HoverModel: ObservableObject {
    @Published var hovered = false
}

struct CardPillButton: View {
    let title: String
    let prominent: Bool
    var disabled: Bool = false
    var minWidth: CGFloat = 0
    var height: CGFloat = 30
    let action: () -> Void

    @Environment(\.colorScheme) private var colorScheme
    @StateObject private var hover = HoverModel()

    var body: some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 13, weight: prominent ? .semibold : .medium))
                .foregroundStyle(foreground)
                .padding(.horizontal, prominent ? 16 : 14)
                .frame(minWidth: minWidth, minHeight: height, maxHeight: height)
                .background(background, in: Capsule())
                .overlay(
                    Capsule()
                        .strokeBorder(borderColor, lineWidth: prominent ? 0 : 0.5)
                )
        }
        .buttonStyle(.plain)
        .disabled(disabled)
        .onHover { hover.hovered = $0 }
        .animation(.easeOut(duration: 0.12), value: hover.hovered)
    }

    private var foreground: Color {
        if disabled { return prominent ? Color.white.opacity(0.55) : Color.secondary.opacity(0.6) }
        return prominent ? .white : .primary
    }

    private var background: Color {
        if prominent {
            let base = Color.accentColor
            if disabled { return base.opacity(0.40) }
            return hover.hovered ? base.opacity(0.88) : base
        } else {
            if colorScheme == .dark {
                return Color.white.opacity(hover.hovered ? 0.17 : 0.11)
            } else {
                return Color.black.opacity(hover.hovered ? 0.11 : 0.06)
            }
        }
    }

    private var borderColor: Color {
        colorScheme == .dark ? Color.white.opacity(0.10) : Color.black.opacity(0.06)
    }
}

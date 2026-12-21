import AppKit
import Combine
import QuartzCore
import SkyDriveCore
import SwiftUI

/// What the person is being offered while typing, and which line is picked with the arrow keys.
@MainActor
final class SuggestionModel: ObservableObject {
    @Published private(set) var items: [CommandSuggestion] = []
    @Published var selected: Int?
    private var suggester: CommandSuggester?
    private var builtFor: ObjectIdentifier?
    private var appNames: [String] = []

    /// The suggester is built from the runtime's library once, and again when the runtime is replaced (apps rescanned).
    func attach(_ runtime: SkyDriveRuntime?) {
        guard let runtime, let library = runtime.library else { suggester = nil; builtFor = nil; return }
        let id = ObjectIdentifier(runtime)
        guard id != builtFor else { return }
        builtFor = id
        suggester = CommandSuggester(commands: library.commands)
        appNames = runtime.catalog.entries.map(\.displayName).sorted { $0.localizedCaseInsensitiveCompare($1) == .orderedAscending }
    }

    func update(typed: String) {
        guard let suggester else { clear(); return }
        let values = ["app": appNames, "apps": appNames]
        let found = suggester.suggest(typed, slotValues: values, limit: 5)
        if found != items { items = found; selected = nil }
    }

    func clear() {
        if !items.isEmpty { items = [] }
        selected = nil
    }

    /// ↓ / ↑: false when there is nothing to move through (the key then does its usual job).
    @discardableResult
    func move(_ step: Int) -> Bool {
        guard !items.isEmpty else { return false }
        if let s = selected {
            let next = s + step
            selected = next < 0 ? nil : min(next, items.count - 1)
        } else {
            selected = step > 0 ? 0 : items.count - 1
        }
        return true
    }

    /// The picked line, or the first one when none is picked (Tab).
    func pick(orFirst: Bool) -> CommandSuggestion? {
        if let s = selected, items.indices.contains(s) { return items[s] }
        return orFirst ? items.first : nil
    }
}

/// A hosting view that reacts to the first click: the panel never becomes the key window, so the text field keeps typing.
private final class FirstClickHostingView<Content: View>: NSHostingView<Content> {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

/// The list under the island. It never takes the keyboard from the input field.
@MainActor
final class SuggestPanel {
    private var panel: NSPanel?
    private let model: SuggestionModel
    var onPick: (@MainActor (CommandSuggestion) -> Void)?
    private(set) var isShown = false

    init(model: SuggestionModel) { self.model = model }

    static let width: CGFloat = NotchLayout.pillSize.width
    static let rowHeight: CGFloat = 34

    func show(count: Int) {
        guard count > 0 else { hide(); return }
        let size = NSSize(width: Self.width, height: CGFloat(count) * Self.rowHeight + 14)
        let p = panel ?? makePanel(size: size)
        panel = p
        if let glass = p.contentView {
            glass.frame = NSRect(origin: .zero, size: size)
        }
        p.setContentSize(size)
        let origin = NSPoint(x: origin(for: size).x, y: origin(for: size).y)
        if !p.isVisible {
            p.setFrameOrigin(origin)
            p.alphaValue = 0
            p.orderFrontRegardless()
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion ? 0.1 : 0.16
                p.animator().alphaValue = 1
            }
        } else {
            p.setFrameOrigin(origin)
        }
        isShown = true
    }

    func hide() {
        guard isShown, let p = panel else { return }
        isShown = false
        NSAnimationContext.runAnimationGroup({ ctx in
            ctx.duration = 0.1
            p.animator().alphaValue = 0
        }, completionHandler: { [weak self] in
            MainActor.assumeIsolated { if self?.isShown == false { p.orderOut(nil) } }
        })
    }

    func reposition() {
        guard isShown, let p = panel else { return }
        p.setFrameOrigin(origin(for: p.frame.size))
    }

    private func origin(for size: NSSize) -> NSPoint {
        guard let s = NotchLayout.screen else { return .zero }
        return NSPoint(x: NotchLayout.anchor.originX(width: size.width, in: s.visibleFrame), y: round(NotchLayout.cardTop - size.height))
    }

    private func makePanel(size: NSSize) -> NSPanel {
        let p = NSPanel(contentRect: NSRect(origin: .zero, size: size), styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        p.isOpaque = false
        p.backgroundColor = .clear
        p.hasShadow = true
        p.level = NSWindow.Level(rawValue: NSWindow.Level.screenSaver.rawValue + 2)
        p.collectionBehavior = [.canJoinAllSpaces, .stationary, .fullScreenAuxiliary, .ignoresCycle]
        p.isReleasedWhenClosed = false
        p.hidesOnDeactivate = false
        RecordingVisibility.register(p)

        let list = SuggestionListView(model: model) { [weak self] s in self?.onPick?(s) }
        let host = FirstClickHostingView(rootView: list)
        host.frame = NSRect(origin: .zero, size: size)
        host.autoresizingMask = [.width, .height]
        let radius: CGFloat = 20
        let content: NSView
        if #available(macOS 26.0, *) {
            let glass = NSGlassEffectView(frame: NSRect(origin: .zero, size: size))
            glass.style = .regular
            glass.cornerRadius = radius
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
        content.autoresizingMask = [.width, .height]
        p.contentView = content
        return p
    }
}

private struct SuggestionListView: View {
    @ObservedObject var model: SuggestionModel
    let onPick: (CommandSuggestion) -> Void

    var body: some View {
        VStack(spacing: 0) {
            ForEach(Array(model.items.enumerated()), id: \.element.id) { index, item in
                SuggestionRow(item: item, selected: model.selected == index) { onPick(item) }
            }
        }
        .padding(.vertical, 7)
        .padding(.horizontal, 8)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
    }
}

/// The toolchain of the local builds has no @State, so hover lives in an object (as in CardPillButton).
@MainActor
private final class RowHover: ObservableObject {
    @Published var on = false
}

private struct SuggestionRow: View {
    let item: CommandSuggestion
    let selected: Bool
    let action: () -> Void
    @StateObject private var hover = RowHover()

    var body: some View {
        Button(action: action) {
            HStack(spacing: 10) {
                Image(systemName: item.kind == .value ? "app.dashed" : "text.cursor")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(.secondary)
                    .frame(width: 18)
                Text(item.text)
                    .font(.system(size: 14))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                    .truncationMode(.tail)
                Spacer(minLength: 8)
                Text(item.title)
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            .padding(.horizontal, 10)
            .frame(height: SuggestPanel.rowHeight)
            .background(RoundedRectangle(cornerRadius: 11, style: .continuous).fill(Color.accentColor.opacity(selected ? 0.20 : (hover.on ? 0.10 : 0))))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hover.on = $0 }
    }
}

import AppKit
import SwiftUI
import SkyDriveCore

/// Still frames of the new interface for docs/ui. The real glass is composited by the window server and cannot be drawn into
/// a bitmap, so the material is approximated (a translucent white or dark fill and a hairline); the content on top (layout,
/// type, icons, controls) is the real view tree of each window.
@MainActor
public enum UIFrames {
    public static func renderAll(to directory: URL) throws -> [URL] {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        _ = NSApplication.shared
        var out: [URL] = []
        for dark in [false, true] {
            let suffix = dark ? "dark" : "light"
            let vm = SkyDriveViewModel()

            // The oval: compact idle, ready, listening with live text, thinking.
            let expanded = PillState(); expanded.isExpanded = true
            let compact = PillState(); compact.isExpanded = false
            vm.inputText = ""
            out += try save(pill(vm, state: compact, size: NotchLayout.compactSize), "pill_compact_\(suffix)", dark: dark, radius: NotchLayout.compactSize.height / 2, to: directory)
            out += try save(pill(vm, state: expanded, size: NotchLayout.pillSize), "pill_ready_\(suffix)", dark: dark, radius: NotchLayout.pillSize.height / 2, to: directory)
            vm.isListening = true
            vm.interimTranscript = "открой в Brave ютуб"
            out += try save(pill(vm, state: expanded, size: NotchLayout.pillSize), "pill_listening_\(suffix)", dark: dark, radius: NotchLayout.pillSize.height / 2, to: directory)
            vm.isListening = false
            vm.interimTranscript = ""
            vm.inputText = "отправь Маше что я опаздываю"
            vm.preview(.executing(thinking: true))
            out += try save(pill(vm, state: expanded, size: NotchLayout.pillSize), "pill_thinking_\(suffix)", dark: dark, radius: NotchLayout.pillSize.height / 2, to: directory)

            vm.preview(.executing(thinking: false))
            vm.showStep(index: 1, total: 3, caption: "Открываю YouTube")
            out += try save(pill(vm, state: expanded, size: NotchLayout.pillSize), "pill_acting_\(suffix)", dark: dark, radius: 26, to: directory)
            vm.clearStep()
            vm.preview(.awaitingConfirmation(listening: false))
            out += try save(pill(vm, state: expanded, size: NotchLayout.pillSize), "pill_approval_\(suffix)", dark: dark, radius: 26, to: directory)

            // What a result may claim: the same classification the app uses, from fixture facts.
            let done = ResultPresentation.make(RunFacts(status: .succeeded, planned: ["br.tab.open"],
                                                        results: [StepFact(summary: "Открыт youtube.com в Brave")]))
            let unverified = ResultPresentation.make(RunFacts(status: .succeeded, planned: ["ax.click_name"],
                                                              results: [StepFact(summary: "Нажато «Воспроизвести»", confirmed: false)]))
            vm.inputText = ""
            vm.preview(.idle)
            for (name, result) in [("done", done), ("unverified", unverified)] {
                vm.preview(result)
                out += try save(pill(vm, state: expanded, size: NotchLayout.pillSize), "pill_\(name)_\(suffix)", dark: dark, radius: NotchLayout.pillSize.height / 2, to: directory)
            }
            vm.clearResult()

            // Cards.
            let card = CardPanel()
            out += try save(card.makeContentView(kind: .question, lines: ["Отправить сообщение: «я опаздываю»", "Маша"], primary: "Отправить", secondary: "Отмена", width: CardPanel.width),
                            "card_question_\(suffix)", dark: dark, radius: 22, width: CardPanel.width, to: directory)
            out += try save(card.makeContentView(kind: .question, lines: ["Отправить сообщение", "Маша"], primary: "Отправить", secondary: "Отмена",
                                                 width: CardPanel.width, action: "Отправить сообщение",
                                                 payload: "Я опаздываю минут на пятнадцать, начинайте без меня."),
                            "card_payload_\(suffix)", dark: dark, radius: 22, width: CardPanel.width, to: directory)
            out += try save(card.makeContentView(kind: .note, lines: [unverified.title, unverified.detail ?? ""], primary: nil, secondary: nil, width: CardPanel.width),
                            "card_unverified_\(suffix)", dark: dark, radius: 22, width: CardPanel.width, to: directory)
            out += try save(card.makeContentView(kind: .permission, lines: ["Универсальный доступ", "Нажимать кнопки в других приложениях"], primary: "Открыть настройки", secondary: "Не сейчас", width: CardPanel.width),
                            "card_permission_\(suffix)", dark: dark, radius: 22, width: CardPanel.width, to: directory)
            for full in [false, true] {
                let titles = (1...19).map { "Вкладка \($0)" }
                let review = card.makeContentView(kind: .question, lines: ["Закрыть вкладки", "Тестовый браузер"], primary: "Закрыть", secondary: "Отмена", width: CardPanel.width, items: titles, expanded: full)
                out += try save(review, "card_19_\(full ? "full" : "preview")_\(suffix)", dark: dark, radius: 24, width: CardPanel.width, to: directory)
            }
            let noteW = card.preferredWidth(kind: .note, lines: ["Громкость 40%"])
            out += try save(card.makeContentView(kind: .note, lines: ["Громкость 40%"], primary: nil, secondary: nil, width: noteW),
                            "card_reply_\(suffix)", dark: dark, radius: 22, width: noteW, to: directory)

            // Windows.
            let settings = SettingsView(model: SettingsModel(viewModel: vm))
            out += try saveWindow(AnyView(settings), "settings_\(suffix)", dark: dark, size: SettingsView.windowSize, to: directory)
            let models = SettingsModel(viewModel: vm)
            models.selectedTab = .model
            out += try saveWindow(AnyView(SettingsView(model: models)), "settings_model_\(suffix)", dark: dark, size: CGSize(width: 800, height: 510), to: directory)
            vm.scanDone = 214; vm.scanTotal = 361
            out += try saveWindow(AnyView(StickerView(text: "Сегодня −12°, ветер. Надень шапку и тёплую куртку", tilt: -3, hover: StickerHover())),
                                  "sticker_\(suffix)", dark: dark, size: CGSize(width: 260, height: 130), to: directory)
            let setup = SetupModel(viewModel: vm)
            setup.preview([.microphone: .done, .accessibility: .missing, .voice: .working(0.42), .inputMonitoring: .done,
                           .automation: .missing, .screenRecording: .missing])
            out += try saveWindow(AnyView(SetupView(model: setup, version: "0.0.2-beta", appeared: true)), "setup_\(suffix)", dark: dark, size: CGSize(width: 560, height: 744), to: directory)
        }
        return out
    }

    // MARK: pieces

    private static func pill(_ vm: SkyDriveViewModel, state: PillState, size: NSSize) -> NSView {
        let host = NSHostingView(rootView: PillView(viewModel: vm, state: state, suggestions: SuggestionModel(), onMic: {}, onClose: {}, onExpand: {}, onCompactHover: { _ in }))
        host.frame = NSRect(origin: .zero, size: size)
        return host
    }

    private static func save(_ content: NSView, _ name: String, dark: Bool, radius: CGFloat, width: CGFloat? = nil, to dir: URL) throws -> [URL] {
        let size: CGSize
        if let width {
            content.frame = NSRect(x: 0, y: 0, width: width, height: 10)
            content.layoutSubtreeIfNeeded()
            size = CGSize(width: width, height: max(48, content.fittingSize.height))
        } else {
            size = content.frame.size
        }
        content.frame = NSRect(origin: .zero, size: size)
        guard let inner = snapshot(content, size: size, dark: dark) else { return [] }
        let pad: CGFloat = 36
        let canvas = CGSize(width: size.width + pad * 2, height: size.height + pad * 2)
        guard let ctx = context(canvas, scale: 2) else { return [] }
        wallpaper(ctx, canvas, dark: dark)
        let rect = CGRect(x: pad, y: pad, width: size.width, height: size.height)
        let path = CGPath(roundedRect: rect, cornerWidth: radius, cornerHeight: radius, transform: nil)
        ctx.saveGState()
        ctx.setShadow(offset: CGSize(width: 0, height: -6), blur: 22, color: NSColor.black.withAlphaComponent(dark ? 0.55 : 0.22).cgColor)
        ctx.addPath(path)
        ctx.setFillColor((dark ? NSColor(white: 0.16, alpha: 0.86) : NSColor(white: 1, alpha: 0.80)).cgColor)
        ctx.fillPath()
        ctx.restoreGState()
        ctx.addPath(path)
        ctx.setStrokeColor(NSColor.white.withAlphaComponent(dark ? 0.16 : 0.9).cgColor)
        ctx.setLineWidth(1)
        ctx.strokePath()
        ctx.saveGState()
        ctx.addPath(path); ctx.clip()
        ctx.draw(inner, in: rect)
        ctx.restoreGState()
        return try write(ctx, name, to: dir)
    }

    private static func saveWindow(_ view: AnyView, _ name: String, dark: Bool, size: CGSize, to dir: URL) throws -> [URL] {
        let host = NSHostingView(rootView: view)
        host.frame = NSRect(origin: .zero, size: size)
        guard let inner = snapshot(host, size: size, dark: dark, opaqueBackground: true) else { return [] }
        let pad: CGFloat = 28
        let canvas = CGSize(width: size.width + pad * 2, height: size.height + pad * 2)
        guard let ctx = context(canvas, scale: 2) else { return [] }
        wallpaper(ctx, canvas, dark: dark)
        let rect = CGRect(x: pad, y: pad, width: size.width, height: size.height)
        let path = CGPath(roundedRect: rect, cornerWidth: 14, cornerHeight: 14, transform: nil)
        ctx.saveGState()
        ctx.setShadow(offset: CGSize(width: 0, height: -8), blur: 26, color: NSColor.black.withAlphaComponent(0.35).cgColor)
        var background = NSColor.windowBackgroundColor.cgColor
        NSAppearance(named: dark ? .darkAqua : .aqua)?.performAsCurrentDrawingAppearance { background = NSColor.windowBackgroundColor.cgColor }
        ctx.addPath(path); ctx.setFillColor(background); ctx.fillPath()
        ctx.restoreGState()
        ctx.saveGState()
        ctx.addPath(path); ctx.clip()
        ctx.draw(inner, in: rect)
        ctx.restoreGState()
        return try write(ctx, name, to: dir)
    }

    /// Draws a view tree the way AppKit would on screen, with the given appearance.
    private static func snapshot(_ view: NSView, size: CGSize, dark: Bool, opaqueBackground: Bool = false) -> CGImage? {
        let appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        let win = NSWindow(contentRect: CGRect(origin: .zero, size: size), styleMask: [.borderless], backing: .buffered, defer: false)
        win.appearance = appearance
        win.isReleasedWhenClosed = false
        win.contentView = view
        view.appearance = appearance
        view.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.25))
        view.layoutSubtreeIfNeeded()
        guard let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { return nil }
        appearance?.performAsCurrentDrawingAppearance { view.cacheDisplay(in: view.bounds, to: rep) }
        return rep.cgImage
    }

    private static func context(_ size: CGSize, scale: CGFloat) -> CGContext? {
        let ctx = CGContext(data: nil, width: Int(size.width * scale), height: Int(size.height * scale), bitsPerComponent: 8, bytesPerRow: 0,
                            space: CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        ctx?.scaleBy(x: scale, y: scale)
        return ctx
    }

    private static func wallpaper(_ ctx: CGContext, _ size: CGSize, dark: Bool) {
        let colors: [CGColor] = dark
            ? [NSColor(red: 0.07, green: 0.09, blue: 0.16, alpha: 1).cgColor, NSColor(red: 0.20, green: 0.15, blue: 0.30, alpha: 1).cgColor]
            : [NSColor(red: 0.74, green: 0.83, blue: 0.95, alpha: 1).cgColor, NSColor(red: 0.93, green: 0.84, blue: 0.90, alpha: 1).cgColor]
        guard let g = CGGradient(colorsSpace: CGColorSpace(name: CGColorSpace.sRGB), colors: colors as CFArray, locations: [0, 1]) else { return }
        ctx.drawLinearGradient(g, start: CGPoint(x: 0, y: size.height), end: CGPoint(x: size.width, y: 0), options: [])
    }

    private static func write(_ ctx: CGContext, _ name: String, to dir: URL) throws -> [URL] {
        guard let image = ctx.makeImage() else { return [] }
        let rep = NSBitmapImageRep(cgImage: image)
        guard let data = rep.representation(using: .png, properties: [:]) else { return [] }
        let url = dir.appendingPathComponent("\(name).png")
        try data.write(to: url)
        return [url]
    }
}

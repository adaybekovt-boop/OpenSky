import AppKit
import QuartzCore
import SkyDriveCore

/// Renders still frames of the cursor (rest, flight, click, target highlight, thinking) on light and dark backgrounds
/// with the very same layers the live overlay uses. The flight frames sample `CursorFlight`, the same math as the live animation.
@MainActor
public enum CursorFrames {
    static let tile = CGSize(width: 420, height: 260)
    /// The mock target: a button in a window card.
    static let button = CGRect(x: 150, y: 70, width: 120, height: 38)      // y-up

    public static func renderAll(to directory: URL) throws -> [URL] {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        var written: [URL] = []
        var sheetTiles: [[CGImage]] = [[], []]
        let names = ["rest", "moving", "click", "target", "thinking"]
        for (row, dark) in [false, true].enumerated() {
            for name in names {
                let (root, _) = scene(name: name, dark: dark)
                guard let image = bitmap(of: root, scale: 2) else { continue }
                let url = directory.appendingPathComponent("\(name)_\(dark ? "dark" : "light").png")
                try write(image, to: url)
                written.append(url)
                sheetTiles[row].append(image)
            }
        }
        // contact sheet, one row per background
        let cols = names.count
        let w = Int(tile.width) * cols, h = Int(tile.height) * 2
        if let ctx = context(width: w, height: h) {
            for (row, tiles) in sheetTiles.enumerated() {
                for (col, img) in tiles.enumerated() {
                    ctx.draw(img, in: CGRect(x: CGFloat(col) * tile.width, y: CGFloat(1 - row) * tile.height, width: tile.width, height: tile.height))
                }
            }
            if let sheet = ctx.makeImage() {
                let url = directory.appendingPathComponent("cursor_sheet.png")
                try write(sheet, to: url)
                written.append(url)
            }
        }
        return written
    }

    // MARK: scenes

    static func scene(name: String, dark: Bool) -> (CALayer, AgentCursor) {
        let root = CALayer()
        root.bounds = CGRect(origin: .zero, size: tile)
        root.anchorPoint = .zero
        root.position = .zero
        background(root, dark: dark)

        let cursor = AgentCursor()
        let center = CGPoint(x: button.midX, y: button.midY)
        let ring = CAShapeLayer(), flash = CAShapeLayer()
        for l in [ring, flash] { l.opacity = 0; root.addSublayer(l) }
        let path = CGPath(roundedRect: button.insetBy(dx: -6, dy: -6), cornerWidth: 10, cornerHeight: 10, transform: nil)
        func styleRing() {
            ring.path = path
            ring.strokeColor = AgentCursor.accent.withAlphaComponent(0.95).cgColor
            ring.fillColor = AgentCursor.accent.withAlphaComponent(0.10).cgColor
            ring.lineWidth = 1.5
            ring.shadowColor = AgentCursor.accent.cgColor; ring.shadowOpacity = 0.8; ring.shadowRadius = 8; ring.shadowOffset = .zero
            ring.opacity = 1
        }
        func styleFlash(_ a: CGFloat) {
            flash.path = CGPath(roundedRect: button.insetBy(dx: -4, dy: -4), cornerWidth: 10, cornerHeight: 10, transform: nil)
            flash.fillColor = AgentCursor.accentSoft.withAlphaComponent(0.22 * a).cgColor
            flash.strokeColor = NSColor.white.withAlphaComponent(0.9 * a).cgColor
            flash.lineWidth = 1.5
            flash.opacity = 1
        }

        switch name {
        case "rest":
            cursor.holder.position = CGPoint(x: 130, y: 170)
            cursor.pose()
            root.addSublayer(cursor.holder)
        case "moving":
            let from = CGPoint(x: 70, y: 200), to = center
            let flight = CursorFlight(from: from, to: to)
            for (i, f) in [0.16, 0.26, 0.37, 0.48, 0.6, 0.72].enumerated() {
                let ghost = AgentCursor()
                ghost.holder.position = flight.position(at: f * flight.duration)
                ghost.pose(glowOpacity: 0.3)
                ghost.holder.opacity = Float(0.10 + 0.07 * Double(i))
                root.addSublayer(ghost.holder)
            }
            cursor.holder.position = flight.position(at: 0.86 * flight.duration)
            cursor.pose()
            root.addSublayer(cursor.holder)
        case "click":
            styleRing()
            styleFlash(0.55)
            cursor.holder.position = center
            cursor.pose(squeeze: 0.82, ring: 0.35)
            root.addSublayer(cursor.holder)
        case "target":
            styleRing()
            cursor.holder.position = CGPoint(x: button.midX - 6, y: button.midY + 4)
            cursor.pose()
            cursor.setCaption("Нажимаю «Сохранить»", flipLeft: false)
            cursor.removeCaptionAnimation()
            root.addSublayer(cursor.holder)
        case "thinking":
            cursor.holder.position = CGPoint(x: 150, y: 150)
            cursor.pose(thinking: true)
            root.addSublayer(cursor.holder)
        default: break
        }
        return (root, cursor)
    }

    static func background(_ root: CALayer, dark: Bool) {
        let bg = CAGradientLayer()
        bg.frame = root.bounds
        bg.colors = dark
            ? [NSColor(srgbRed: 0.11, green: 0.12, blue: 0.15, alpha: 1).cgColor, NSColor(srgbRed: 0.06, green: 0.07, blue: 0.09, alpha: 1).cgColor]
            : [NSColor(srgbRed: 0.95, green: 0.95, blue: 0.97, alpha: 1).cgColor, NSColor(srgbRed: 0.88, green: 0.90, blue: 0.94, alpha: 1).cgColor]
        bg.startPoint = CGPoint(x: 0, y: 1); bg.endPoint = CGPoint(x: 1, y: 0)
        root.addSublayer(bg)
        let card = CALayer()
        card.frame = CGRect(x: 36, y: 28, width: 348, height: 204)
        card.cornerRadius = 14
        card.backgroundColor = (dark ? NSColor(white: 1, alpha: 0.07) : NSColor(white: 1, alpha: 0.85)).cgColor
        card.borderColor = (dark ? NSColor(white: 1, alpha: 0.10) : NSColor(white: 0, alpha: 0.07)).cgColor
        card.borderWidth = 0.5
        root.addSublayer(card)
        let line = (dark ? NSColor(white: 1, alpha: 0.16) : NSColor(white: 0, alpha: 0.10)).cgColor
        for (i, w) in [220.0, 170.0, 250.0].enumerated() {
            let l = CALayer()
            l.frame = CGRect(x: 58, y: 196 - CGFloat(i) * 22, width: w, height: 8)
            l.cornerRadius = 4; l.backgroundColor = line
            root.addSublayer(l)
        }
        let b = CALayer()
        b.frame = button
        b.cornerRadius = 10
        b.backgroundColor = (dark ? NSColor(srgbRed: 0.25, green: 0.45, blue: 0.95, alpha: 1) : NSColor(srgbRed: 0.0, green: 0.48, blue: 1.0, alpha: 1)).cgColor
        root.addSublayer(b)
        let t = CATextLayer()
        t.string = "Сохранить"
        t.font = NSFont.systemFont(ofSize: 14, weight: .semibold)
        t.fontSize = 14
        t.foregroundColor = NSColor.white.cgColor
        t.alignmentMode = .center
        t.contentsScale = 2
        t.frame = CGRect(x: button.minX, y: button.minY + 9, width: button.width, height: 20)
        root.addSublayer(t)
    }

    // MARK: bitmap

    static func context(width: Int, height: Int) -> CGContext? {
        CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                  space: CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB(),
                  bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)
    }

    static func bitmap(of layer: CALayer, scale: CGFloat) -> CGImage? {
        guard let ctx = context(width: Int(tile.width * scale), height: Int(tile.height * scale)) else { return nil }
        ctx.scaleBy(x: scale, y: scale)
        layer.render(in: ctx)
        return ctx.makeImage()
    }

    static func write(_ image: CGImage, to url: URL) throws {
        guard let dest = CGImageDestinationCreateWithURL(url as CFURL, "public.png" as CFString, 1, nil) else {
            throw NSError(domain: "SkyDriveUI", code: 1, userInfo: [NSLocalizedDescriptionKey: "не удалось создать \(url.lastPathComponent)"])
        }
        CGImageDestinationAddImage(dest, image, nil)
        guard CGImageDestinationFinalize(dest) else {
            throw NSError(domain: "SkyDriveUI", code: 2, userInfo: [NSLocalizedDescriptionKey: "не удалось записать \(url.lastPathComponent)"])
        }
    }
}

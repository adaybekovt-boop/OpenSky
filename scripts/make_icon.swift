// Builds Resources/AppIcon.icns from the logo (Resources/Logo-source.png): finds its rounded square on the white
// backdrop, cuts it out along its own edge and places it on the macOS icon grid (824 of 1024, soft shadow).
// Run: swift scripts/make_icon.swift .
import AppKit

let root = URL(fileURLWithPath: CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : ".")
let src = NSBitmapImageRep(data: try! Data(contentsOf: root.appendingPathComponent("Resources/Logo-source.png")))!
let w = src.pixelsWide, h = src.pixelsHigh

// The square's edges: along the middle row and column, the first pixels that are not the white backdrop.
func isBackdrop(_ x: Int, _ y: Int) -> Bool {
    guard let c = src.colorAt(x: x, y: y)?.usingColorSpace(.sRGB) else { return true }
    return c.redComponent > 0.985 && c.greenComponent > 0.985 && c.blueComponent > 0.985
}
// The square's light fill: a few pixels in a row of it (stray dark specks at the very edge do not count).
func squareStarts(_ x: Int, _ y: Int, dx: Int, dy: Int) -> Bool {
    (0..<4).allSatisfy { i in
        guard let c = src.colorAt(x: x + dx * i, y: y + dy * i)?.usingColorSpace(.sRGB) else { return false }
        return !isBackdrop(x + dx * i, y + dy * i) && c.redComponent > 0.8
    }
}
let midY = h / 2, midX = w / 2
let margin = 12
let left = (margin..<w).first { squareStarts($0, midY, dx: 1, dy: 0) }!
let right = (0..<(w - margin)).reversed().first { squareStarts($0, midY, dx: -1, dy: 0) }!
let top = (margin..<h).first { squareStarts(midX, $0, dx: 0, dy: 1) }!
let bottom = (0..<(h - margin)).reversed().first { squareStarts(midX, $0, dx: 0, dy: -1) }!
let crop = CGRect(x: left, y: top, width: right - left + 1, height: bottom - top + 1)
print("square at \(crop)")
// Near the edges the white backdrop becomes transparent; the middle is left alone (the eyes are white too).
let keyed: CGImage = {
    let base = src.cgImage!.cropping(to: crop)!
    let cw = base.width, ch = base.height
    var px = [UInt8](repeating: 0, count: cw * ch * 4)
    let space = CGColorSpace(name: CGColorSpace.sRGB)!
    let info = CGImageAlphaInfo.premultipliedLast.rawValue
    let ctx = CGContext(data: &px, width: cw, height: ch, bitsPerComponent: 8, bytesPerRow: cw * 4, space: space, bitmapInfo: info)!
    ctx.draw(base, in: CGRect(x: 0, y: 0, width: cw, height: ch))
    let x0 = cw / 5, x1 = cw * 4 / 5, y0 = ch / 5, y1 = ch * 4 / 5
    for y in 0..<ch { for x in 0..<cw where !(x > x0 && x < x1 && y > y0 && y < y1) {
        let i = (y * cw + x) * 4
        // Soft edge: the white backdrop goes, the square's own rim (a little darker than white) stays.
        let m = Int(min(px[i], px[i + 1], px[i + 2]))
        let a = max(0, min(255, (255 - m) * 255 / 14))
        if a < 255 { for k in 0..<4 { px[i + k] = UInt8(Int(px[i + k]) * a / 255) } }
    } }
    return CGContext(data: &px, width: cw, height: ch, bitsPerComponent: 8, bytesPerRow: cw * 4, space: space, bitmapInfo: info)!.makeImage()!
}()
let cg = keyed

func render(_ px: Int) -> Data {
    let s = CGFloat(px)
    let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: px, pixelsHigh: px, bitsPerSample: 8, samplesPerPixel: 4,
                               hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
    let ctx = NSGraphicsContext.current!.cgContext
    ctx.interpolationQuality = .high
    // The logo's own rounded square, on the macOS grid (824 of 1024), with a soft shadow under it.
    let inset = s * 100 / 1024
    let body = CGRect(x: inset, y: inset * 1.1, width: s - inset * 2, height: s - inset * 2)
    ctx.setShadow(offset: CGSize(width: 0, height: -s * 0.01), blur: s * 0.028, color: NSColor.black.withAlphaComponent(0.25).cgColor)
    ctx.draw(cg, in: body)
    NSGraphicsContext.restoreGraphicsState()
    return rep.representation(using: .png, properties: [:])!
}

let set = root.appendingPathComponent("build/AppIcon.iconset")
try? FileManager.default.removeItem(at: set)
try! FileManager.default.createDirectory(at: set, withIntermediateDirectories: true)
for base in [16, 32, 128, 256, 512] {
    try! render(base).write(to: set.appendingPathComponent("icon_\(base)x\(base).png"))
    try! render(base * 2).write(to: set.appendingPathComponent("icon_\(base)x\(base)@2x.png"))
}
let p = Process()
p.executableURL = URL(fileURLWithPath: "/usr/bin/iconutil")
p.arguments = ["-c", "icns", set.path, "-o", root.appendingPathComponent("Resources/AppIcon.icns").path]
try! p.run(); p.waitUntilExit()
print(p.terminationStatus == 0 ? "Resources/AppIcon.icns" : "iconutil failed")

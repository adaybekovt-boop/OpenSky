import AppKit
import CoreGraphics
import Foundation
import ImageIO
import ScreenCaptureKit

/// A reduced screenshot on its way to the model. Tier 5 only: it exists when the window list has nothing to click.
public struct ScreenImage: Sendable, Equatable {
    public let jpegBase64: String
    public let pixelWidth: Int
    public let pixelHeight: Int
    /// The pictured area in global screen points (origin top-left): the front window, not the whole display.
    public let displayFrame: CGRect

    public init(jpegBase64: String, pixelWidth: Int, pixelHeight: Int, displayFrame: CGRect) {
        self.jpegBase64 = jpegBase64
        self.pixelWidth = pixelWidth
        self.pixelHeight = pixelHeight
        self.displayFrame = displayFrame
    }

    public var mediaType: String { "image/jpeg" }

    /// A point of the picture is a point of the screen.
    public func screenPoint(x: Double, y: Double) -> CGPoint {
        CGPoint(x: displayFrame.minX + x * displayFrame.width / Double(max(1, pixelWidth)),
                y: displayFrame.minY + y * displayFrame.height / Double(max(1, pixelHeight)))
    }
}

private extension CGRect { var area: CGFloat { isNull ? 0 : width * height } }

public enum ScreenCapture {
    /// Asks for nothing: the caller has made sure Screen Recording is granted (`PermissionCenter`), at the moment it is first needed.
    public static func capture(maxSide: Int = 1280, quality: Double = 0.55) async throws -> ScreenImage {
        let (image, frame) = try await captureImage(maxSide: maxSide)
        guard let b64 = jpegBase64(image, quality: quality) else { throw HandError.actionFailed("Не удалось сжать снимок экрана") }
        return ScreenImage(jpegBase64: b64, pixelWidth: image.width, pixelHeight: image.height, displayFrame: frame)
    }

    /// Even a one-off model tool is constrained to the single checked window.
    /// Never combine a second window (e.g. a private browser tab) into a screenshot.
    static func captureImage(maxSide: Int) async throws -> (CGImage, CGRect) {
        let scope = try SceneFocus.current().requireWindow()
        let image = try await captureWindow(scope, maxSide: maxSide)
        return (image, scope.frame)
    }

    /// The regular app that owns the topmost ordinary window on screen (front to back order), SkyDrive itself excluded.
    static func topRegularApp(excluding me: String?) -> NSRunningApplication? {
        guard let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] else { return nil }
        for info in list {
            guard (info[kCGWindowLayer as String] as? Int) == 0,
                  let pid = info[kCGWindowOwnerPID as String] as? pid_t,
                  let app = NSRunningApplication(processIdentifier: pid),
                  app.activationPolicy == .regular, app.bundleIdentifier != me else { continue }
            return app
        }
        return nil
    }

    static func jpegBase64(_ image: CGImage, quality: Double) -> String? {
        let data = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(data, "public.jpeg" as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(dest, image, [kCGImageDestinationLossyCompressionQuality: quality] as CFDictionary)
        guard CGImageDestinationFinalize(dest) else { return nil }
        return (data as Data).base64EncodedString()
    }
}

/// Tier 5: look at the screen. The model gets the picture; every click it makes still goes through the engine.
struct ScreenOps: OperationHandler {
    let ops = ["screen.capture"]

    func tier(of op: OpCall) -> HandTier { .screenshotModel }

    func preflight(_ op: OpCall, context ctx: ExecContext) async throws -> OpPreflight {
        // Screen Recording is asked for here and nowhere else: the first time a screenshot is really needed.
        let st = await PermissionCenter.shared.ensure(.screenRecording, reason: "Смотреть на экран", events: ctx.events)
        if st != .granted { return .refuse("Нужна «Запись экрана»: включите её в Системных настройках и повторите") }
        return .proceed
    }

    func perform(_ op: OpCall, context ctx: ExecContext) async throws -> HandActionResult {
        try Task.checkCancellation()
        ctx.markFirst()
        ctx.events?.emit(.overlaySuspended(true))
        defer { ctx.events?.emit(.overlaySuspended(false)) }
        try await Task.sleep(for: .milliseconds(80))         // the overlay needs a moment to step aside
        let shot = try await ScreenCapture.capture()
        return HandActionResult(tier: .screenshotModel, summary: "Снимок экрана \(shot.pixelWidth)×\(shot.pixelHeight)", image: shot)
    }
}

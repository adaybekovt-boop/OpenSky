import CoreGraphics
import CoreMedia
import CoreVideo
import Foundation
@preconcurrency import ScreenCaptureKit

/// One serial callback queue per active stream. Copy only completed images into
/// detached memory, never hold an IOSurface, never enqueue a Task for every frame.
final class SceneStream: NSObject, SCStreamOutput, SCStreamDelegate, Sendable {
    enum End: Sendable, Equatable { case scopeChanged, blank, stoppedByUser, failed }
    let scope: SceneScope
    let revision: UInt64
    private let buffer: SceneBuffer
    private let stillAllowed: @Sendable (SceneScope) -> Bool
    private let ended: @Sendable (UInt64, End) -> Void
    private static let colorSpace = CGColorSpaceCreateDeviceRGB()
    private let queue = DispatchQueue(label: "SkyDrive.scene.frames", qos: .utility, autoreleaseFrequency: .workItem)

    init(scope: SceneScope, buffer: SceneBuffer,
         stillAllowed: @escaping @Sendable (SceneScope) -> Bool = { SceneFocus.current() == .window($0) },
         ended: @escaping @Sendable (UInt64, End) -> Void) {
        self.scope = scope
        self.buffer = buffer
        self.revision = buffer.begin(scope)
        self.stillAllowed = stillAllowed
        self.ended = ended
    }

    static func configuration(scope: SceneScope, rate: SceneRate) -> SCStreamConfiguration {
        let size = rate.size(for: scope.frame)
        let config = SCStreamConfiguration()
        config.width = Int(size.width)
        config.height = Int(size.height)
        config.minimumFrameInterval = CMTime(value: CMTimeValue(rate.seconds), timescale: CMTimeScale(rate.fps))
        config.pixelFormat = kCVPixelFormatType_32BGRA
        config.queueDepth = 3
        config.preservesAspectRatio = true
        config.scalesToFit = true
        config.ignoreShadowsSingleWindow = true
        config.showsCursor = false
        config.capturesAudio = false
        if #available(macOS 14.2, *) { config.includeChildWindows = false }
        if #available(macOS 15.0, *) { config.captureMicrophone = false }
        return config
    }

    func makeStream(window: SCWindow, rate: SceneRate) throws -> SCStream {
        guard window.windowID == scope.windowID, window.owningApplication?.processID == scope.pid,
              window.isOnScreen, window.windowLayer == 0 else { throw CancellationError() }
        let filter = SCContentFilter(desktopIndependentWindow: window)
        let stream = SCStream(filter: filter, configuration: Self.configuration(scope: scope, rate: rate), delegate: self)
        try stream.addStreamOutput(self, type: .screen, sampleHandlerQueue: queue)
        return stream
    }

    private func invalidate(_ reason: End) {
        guard buffer.accepts(revision) else { return }
        buffer.clear(ifRevision: revision)
        ended(revision, reason)
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        let ns = error as NSError
        let userStopped = ns.code == SCStreamError.Code.userStopped.rawValue ||
            ns.code == SCStreamError.Code.userDeclined.rawValue
        // The OS can deliver .stopped before the reason for the stop.
        // Honour an explicit user stop even when that frame already cleared RAM.
        if userStopped {
            buffer.clear(ifRevision: revision)
            ended(revision, .stoppedByUser)
        } else { invalidate(.failed) }
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer sample: CMSampleBuffer, of type: SCStreamOutputType) {
        consume(sample, of: type, at: ProcessInfo.processInfo.systemUptime)
    }

    func consume(_ sample: CMSampleBuffer, of type: SCStreamOutputType, at now: TimeInterval) {
        guard type == .screen, sample.isValid, buffer.accepts(revision),
              let info = (CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: false)
                          as? [[SCStreamFrameInfo: Any]])?.first,
              let raw = info[.status] as? Int, let status = SCFrameStatus(rawValue: raw) else { return }
        switch status {
        case .complete, .started:
            guard let pixelBuffer = sample.imageBuffer else { return }
            receive(pixelBuffer, at: now)
        case .idle:
            buffer.heartbeat(revision: revision, at: now)
        case .blank, .suspended:
            invalidate(.blank)
        case .stopped:
            // Every stop issued by this app first retires the revision. A stop
            // notification on a live revision must not re-enable system sharing.
            invalidate(.stoppedByUser)
        @unknown default:
            invalidate(.failed)
        }
    }

    /// This is also the test seam for generated CVPixelBuffers. No production caller
    /// bypasses the per-frame focus and privacy checks.
    func receive(_ pixels: CVPixelBuffer, at now: TimeInterval) {
        guard buffer.accepts(revision) else { return }
        guard stillAllowed(scope) else { invalidate(.scopeChanged); return }
        guard CVPixelBufferGetPixelFormatType(pixels) == kCVPixelFormatType_32BGRA,
              CVPixelBufferLockBaseAddress(pixels, .readOnly) == kCVReturnSuccess else { return }
        defer { CVPixelBufferUnlockBaseAddress(pixels, .readOnly) }
        let width = CVPixelBufferGetWidth(pixels), height = CVPixelBufferGetHeight(pixels)
        let stride = CVPixelBufferGetBytesPerRow(pixels)
        guard width > 0, height > 0, stride >= width * 4, height <= SceneBuffer.maxBytes / stride,
              let base = CVPixelBufferGetBaseAddress(pixels) else { return }
        if buffer.reuseIfIdentical(base, width: width, height: height, stride: stride, revision: revision, at: now) { return }
        let signature = SceneBuffer.signature(base: base, width: width, height: height, stride: stride)
        guard let bytes = CFDataCreate(nil, base.assumingMemoryBound(to: UInt8.self), stride * height),
              let provider = CGDataProvider(data: bytes),
              let image = CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32,
                                  bytesPerRow: stride, space: Self.colorSpace,
                                  bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedFirst.rawValue)
                                      .union(.byteOrder32Little),
                                  provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent)
        else { return }
        buffer.insert(image, signature: signature, revision: revision, at: now, storage: bytes)
    }
}

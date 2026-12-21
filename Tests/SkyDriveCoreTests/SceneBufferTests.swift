import CoreGraphics
import CoreVideo
import CoreMedia
import Foundation
import ScreenCaptureKit
import Testing
@testable import SkyDriveCore

enum SceneFixture {
    static let scope = SceneScope(pid: 501, windowID: 1, titleID: 41,
                                  frame: CGRect(x: -1200, y: 100, width: 1000, height: 600))

    static func image(_ width: Int = 1000, _ height: Int = 600) throws -> CGImage {
        let context = try #require(CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                                           bytesPerRow: width * 4, space: CGColorSpaceCreateDeviceRGB(),
                                           bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        return try #require(context.makeImage())
    }

    static func sample(_ pixels: CVPixelBuffer, status: SCFrameStatus?) throws -> CMSampleBuffer {
        var format: CMVideoFormatDescription?
        let madeFormat = CMVideoFormatDescriptionCreateForImageBuffer(allocator: kCFAllocatorDefault,
                                                                     imageBuffer: pixels, formatDescriptionOut: &format)
        try #require(madeFormat == noErr)
        let descriptor = try #require(format)
        var timing = CMSampleTimingInfo(duration: .invalid, presentationTimeStamp: .zero, decodeTimeStamp: .invalid)
        var sample: CMSampleBuffer?
        let madeSample = CMSampleBufferCreateReadyWithImageBuffer(allocator: kCFAllocatorDefault, imageBuffer: pixels,
                                                                formatDescription: descriptor, sampleTiming: &timing,
                                                                sampleBufferOut: &sample)
        try #require(madeSample == noErr)
        let result = try #require(sample)
        if let status {
            let attachments = try #require(CMSampleBufferGetSampleAttachmentsArray(result, createIfNecessary: true))
            let pointer = try #require(CFArrayGetValueAtIndex(attachments, 0))
            let row = Unmanaged<NSMutableDictionary>.fromOpaque(pointer).takeUnretainedValue()
            row[SCStreamFrameInfo.status.rawValue] = NSNumber(value: status.rawValue)
        }
        return result
    }

    static func pixels(_ value: UInt8 = 65) throws -> CVPixelBuffer {
        var result: CVPixelBuffer?
        let status = CVPixelBufferCreate(nil, 128, 84, kCVPixelFormatType_32BGRA, nil, &result)
        try #require(status == kCVReturnSuccess)
        let pixels = try #require(result)
        CVPixelBufferLockBaseAddress(pixels, [])
        defer { CVPixelBufferUnlockBaseAddress(pixels, []) }
        memset(CVPixelBufferGetBaseAddress(pixels), Int32(value), CVPixelBufferGetDataSize(pixels))
        return pixels
    }

    @discardableResult
    static func add(_ memory: SceneBuffer, _ token: UInt64, _ time: Double, _ value: UInt8) throws -> SceneFrame {
        try #require(memory.insert(try image(), signature: [UInt8](repeating: value, count: 640),
                                   revision: token, at: time))
        return try #require(memory.read(scope: scope, at: time))
    }
}

@Suite("Single-window screen memory")
struct SceneBufferTests {
    private let scope = SceneFixture.scope

    @Test func streamAttachmentsRejectAudioMissingMetadataAndLateFrames() throws {
        let pixels = try SceneFixture.pixels(28)
        let regular = try SceneFixture.sample(pixels, status: .complete)
        let started = try SceneFixture.sample(pixels, status: .started)
        let idle = try SceneFixture.sample(pixels, status: .idle)
        let missing = try SceneFixture.sample(pixels, status: nil)
        for end in [SCFrameStatus.blank, .suspended, .stopped] {
            let b = SceneBuffer()
            let reason = Guarded<SceneStream.End?>(nil)
            let sink = SceneStream(scope: scope, buffer: b, stillAllowed: { _ in true },
                                   ended: { _, result in reason.withLock { $0 = result } })
            sink.consume(regular, of: .audio, at: 1)
            sink.consume(missing, of: .screen, at: 1)
            #expect(b.footprint.count == 0)
            sink.consume(started, of: .screen, at: 2)
            #expect(b.footprint.count == 1)
            sink.consume(regular, of: .screen, at: 3)
            sink.consume(idle, of: .screen, at: 6)
            #expect(b.read(scope: scope, at: 6, maxAge: 0.1)?.id == 1)
            let terminal = try SceneFixture.sample(pixels, status: end)
            sink.consume(terminal, of: .screen, at: 7)
            sink.consume(regular, of: .screen, at: 8)
            #expect(b.footprint.bytes == 0)
            #expect(reason.withLock { $0 } == (end == .stopped ? .stoppedByUser : .blank))
        }
    }

    @Test func energyAndFrameLimits() throws {
        func rate(_ level: LoadGovernor.Level, _ active: Bool, _ fullscreen: Bool = false, _ moving: Bool = false) -> SceneRate? {
            SceneRate.choose(level: level, active: active, fullscreen: fullscreen, moving: moving)
        }
        #expect(rate(.minimal, true) == nil)
        #expect(rate(.full, false, true) == nil)
        #expect(rate(.full, true, true)?.fps == 6)
        #expect(rate(.full, false)?.fps == 1)
        #expect(rate(.full, false, false, true)?.seconds == 2)
        #expect(rate(.light, true)?.fps == 3)
        #expect(rate(.light, false)?.seconds == 2)
        let profile = try #require(rate(.light, false))
        let config = SceneStream.configuration(scope: scope, rate: profile)
        #expect(config.queueDepth == 3)
        #expect(!config.capturesAudio && !config.showsCursor)
        #expect(config.minimumFrameInterval.seconds == 2)
        if #available(macOS 15, *) { #expect(!config.captureMicrophone && !config.includeChildWindows) }
        #expect(config.width == 1280 && config.height == 768)
        #expect(profile.size(for: CGRect(x: 0, y: 0, width: 2000, height: 4000)).height == 1280)
    }

    @Test func noTimelineForBlinkingCaretAndNoStaleOCR() throws {
        let b = SceneBuffer()
        let rev = b.begin(scope)
        let initial = try SceneFixture.add(b, rev, 1, 255)
        b.remember("cached", for: initial)
        b.heartbeat(revision: rev, at: 20)
        #expect(b.read(scope: scope, at: 20.5)?.id == initial.id)
        #expect(b.text(for: initial) == "cached")
        var sig = [UInt8](repeating: 255, count: 640)
        sig[0] = 0
        let ok = b.insert(try SceneFixture.image(), signature: sig, revision: rev, at: 21)
        #expect(ok && b.footprint.count == 1)
        #expect(b.text(for: initial) == nil)
        #expect(b.read(scope: scope, at: 24) == nil)
        b.heartbeat(revision: rev, at: 35)
        b.heartbeat(revision: rev, at: 50)
        try SceneFixture.add(b, rev, 51, 0)
        #expect(b.read(scope: scope, previous: true, at: 51)?.time == 50)
        #expect(b.read(scope: scope, previous: true, at: 70.1) == nil)
    }

    @Test func historyAndBytesBounded() throws {
        let b = SceneBuffer(), large = try SceneFixture.image(1440, 1440)
        let rev = b.begin(scope)
        for i in 0..<10 {
            let signature: [UInt8] = i.isMultiple(of: 2) ? [0] : [255]
            #expect(b.insert(large, signature: signature, revision: rev, at: Double(i * 3)))
            #expect(b.footprint.bytes <= 20 * 1024 * 1024)
        }
        #expect(b.footprint.count == 2)
        let next = b.begin(scope)
        for i in 0..<10 { try SceneFixture.add(b, next, Double(i * 3), i.isMultiple(of: 2) ? 0 : 255) }
        #expect(b.footprint.count == 4)
        b.prune(at: 49)
        #expect(b.footprint.count == 0)
        b.clear()
        #expect(b.footprint.bytes == 0)
    }

    @Test func exactDuplicatesKeepOCRButOnePixelIsEnoughToInvalidateIt() throws {
        let b = SceneBuffer()
        let sink = SceneStream(scope: scope, buffer: b, stillAllowed: { _ in true }, ended: { _,_ in })
        let pixels = try SceneFixture.pixels()
        sink.receive(pixels, at: 1)
        let initial = try #require(b.read(scope: scope, at: 1))
        b.remember("keep", for: initial)
        sink.receive(pixels, at: 2)
        #expect(b.read(scope: scope, at: 2)?.id == initial.id)
        #expect(b.text(for: initial) == "keep")
        CVPixelBufferLockBaseAddress(pixels, [])
        CVPixelBufferGetBaseAddress(pixels)?.storeBytes(of: UInt8(255), as: UInt8.self)
        CVPixelBufferUnlockBaseAddress(pixels, [])
        sink.receive(pixels, at: 3)
        #expect(b.read(scope: scope, at: 3)?.id != initial.id)
        #expect(b.text(for: initial) == nil && b.footprint.count == 1)
    }

    @Test func motionThrottlesHistoryOnly() throws {
        let b = SceneBuffer()
        let rev = b.begin(scope)
        for n in 0..<10 { try SceneFixture.add(b, rev, Double(n), n.isMultiple(of: 2) ? 0 : 255) }
        #expect(b.isMoving(at: 10))
        #expect(b.footprint.count <= 2)
        #expect(b.read(scope: scope, at: 9)?.id == 10)
        #expect(!b.isMoving(at: 17))
    }

    @Test func clearAndLateCallbacksNeverReviveAnOldStream() throws {
        let b = SceneBuffer()
        let permitted = Guarded(true)
        let stops = Guarded(0)
        let sink = SceneStream(scope: scope, buffer: b, stillAllowed: { _ in permitted.withLock { $0 } },
                               ended: { _,_ in stops.withLock { $0 += 1 } })
        let pixels = try SceneFixture.pixels()
        sink.receive(pixels, at: 1)
        let image = try #require(b.read(scope: scope, at: 1)?.image)
        CVPixelBufferLockBaseAddress(pixels, [])
        memset(CVPixelBufferGetBaseAddress(pixels), 120, CVPixelBufferGetDataSize(pixels))
        CVPixelBufferUnlockBaseAddress(pixels, [])
        let data = try #require(image.dataProvider?.data)
        #expect(CFDataGetBytePtr(data)[0] == 65)
        permitted.withLock { $0 = false }
        sink.receive(pixels, at: 2)
        #expect(stops.withLock { $0 } == 1)
        #expect(b.footprint.count == 0)
        let new = b.begin(scope)
        let current = try SceneFixture.add(b, new, 3, 1)
        b.clear(ifRevision: sink.revision)
        sink.receive(pixels, at: 4)
        #expect(b.read(scope: scope, at: 4)?.revision == current.revision)
        #expect(!b.insert(image, signature: [], revision: new, at: 2.5))
        let other = SceneScope(pid: scope.pid, windowID: scope.windowID, titleID: 88, frame: scope.frame)
        #expect(b.read(scope: other, at: 4) == nil)
        #expect(stops.withLock { $0 } == 1)
    }
}

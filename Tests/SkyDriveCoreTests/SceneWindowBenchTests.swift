import AppKit
import Darwin
import CoreText
import CoreVideo
import Foundation
@preconcurrency import ScreenCaptureKit
import Testing
@testable import SkyDriveCore

/// Opt-in macOS integration test. The only possible source is this process's
/// generated panel. Never ask for access to other windows, save pixels, or call a provider.
/// SKYDRIVE_SCENE_BENCH=1 bash scripts/test.sh -j 2 --filter SceneWindowBenchTests
@Suite("Synthetic window and ScreenCaptureKit")
struct SceneWindowBenchTests {
    private static var uptime: Double { ProcessInfo.processInfo.systemUptime }

    private static func cpu() -> Double {
        var u = rusage()
        getrusage(RUSAGE_SELF, &u)
        return Double(u.ru_utime.tv_sec + u.ru_stime.tv_sec) + Double(u.ru_utime.tv_usec + u.ru_stime.tv_usec) / 1e6
    }

    private static func footprint() -> Double {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<integer_t>.size)
        let result = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
        return result == KERN_SUCCESS ? Double(info.phys_footprint) / 1048576 : -1
    }

    @MainActor
    @Test(.enabled(if: ProcessInfo.processInfo.environment["SKYDRIVE_SCENE_BENCH"] == "1" && SceneFocus.sessionAvailable()))
    func ownedWindow() async throws {
        guard #available(macOS 14.4, *) else { return }
        let app = NSApplication.shared
        app.setActivationPolicy(.prohibited)
        let rect = NSRect(x: 60, y: 60, width: 960, height: 540)
        let panel = NSPanel(contentRect: rect, styleMask: [.borderless, .nonactivatingPanel],
                            backing: .buffered, defer: false)
        panel.level = .normal
        panel.isReleasedWhenClosed = false
        panel.hidesOnDeactivate = false
        panel.isFloatingPanel = false
        panel.hasShadow = false
        panel.ignoresMouseEvents = true
        panel.backgroundColor = .white
        panel.title = "SkyDrive synthetic test"
        let label = NSTextField(labelWithString: "SKYDRIVE 7428")
        label.frame = NSRect(x: 90, y: 230, width: 790, height: 80)
        label.font = .systemFont(ofSize: 48, weight: .bold)
        label.textColor = .black
        panel.contentView?.addSubview(label)
        panel.orderBack(nil)
        panel.display()
        defer { panel.orderOut(nil); panel.close() }
        try await Task.sleep(for: .milliseconds(320))
        let baseline = Self.footprint()
        let ownID = CGWindowID(panel.windowNumber)
        let ownPID = ProcessInfo.processInfo.processIdentifier
        let content = try await SCShareableContent.currentProcess
        let window = try #require(content.windows.first {
            $0.windowID == ownID && $0.owningApplication?.processID == ownPID && $0.isOnScreen
        }, "The synthetic panel must be listed under this process only")
        let scope = SceneScope(pid: ownPID, windowID: ownID, titleID: 1, frame: window.frame)
        let b = SceneBuffer(), frames = Guarded(0), stops = Guarded(0)
        let sink = SceneStream(scope: scope, buffer: b, stillAllowed: { candidate in
            frames.withLock { $0 += 1 }
            return candidate == scope && candidate.pid == getpid()
        }, ended: { _,_ in stops.withLock { $0 += 1 } })
        let idle = try #require(SceneRate.choose(level: .full, active: false, fullscreen: false, moving: false))
        let active = try #require(SceneRate.choose(level: .full, active: true, fullscreen: false, moving: false))
        let stream = try sink.makeStream(window: window, rate: idle)
        try await stream.startCapture()
        var running = true
        defer {
            b.clear()
            if running { stream.stopCapture(completionHandler: nil) }
        }
        for _ in 0..<40 where b.footprint.count == 0 { try await Task.sleep(for: .milliseconds(100)) }
        try #require(b.footprint.count > 0, "ScreenCaptureKit did not deliver the synthetic panel")
        let initial = try #require(b.read(scope: scope, at: Self.uptime, maxAge: 10))
        let idled = frames.withLock { $0 }
        let start = Self.uptime, before = Self.cpu()
        for _ in 0..<4 {
            try await Task.sleep(for: .seconds(2))
            b.prune(at: Self.uptime)
        }
        let idleCost = 100 * (Self.cpu() - before) / (Self.uptime - start)
        let idleFootprint = Self.footprint() - baseline
        let idleCopies = frames.withLock { $0 } - idled
        let fresh = b.read(scope: scope, at: Self.uptime, maxAge: 1.35) != nil
        print(String(format: "SCENE idle %.3f%% CPU, %+.2f MiB, %d copies / 8s, %dx%d fresh=%d",
                     idleCost, idleFootprint, idleCopies, initial.image.width, initial.image.height, fresh ? 1 : 0))

        try await stream.updateConfiguration(SceneStream.configuration(scope: scope, rate: active))
        let motion = Self.uptime, cost = Self.cpu(), changed = frames.withLock { $0 }
        var peak = Double.zero
        for i in 0..<30 {
            label.stringValue = "SKYDRIVE \(8000 + i)"
            panel.backgroundColor = i < 12 ? NSColor(white: 0.72, alpha: 1) : .white
            panel.display()
            try await Task.sleep(for: .milliseconds(155))
            peak = max(peak, Self.footprint() - baseline)
        }
        try await Task.sleep(for: .milliseconds(420))
        let activeCost = 100 * (Self.cpu() - cost) / (Self.uptime - motion)
        let copies = frames.withLock { $0 } - changed
        let final = try #require(b.read(scope: scope, at: Self.uptime, maxAge: 3))
        print(String(format: "SCENE moving %.3f%% CPU (including redraw), %+.2f MiB sampled peak, %d copies, %d frames, %.2f MiB buffer",
                     activeCost, peak, copies, b.footprint.count, Double(b.footprint.bytes) / 1048576))
        #expect(copies > 2)
        #expect(b.footprint.bytes <= SceneBuffer.maxBytes && b.footprint.count <= SceneBuffer.maxFrames)
        #expect(stops.withLock { $0 } == 0)
        let ocrStart = Self.uptime
        let result = try await SceneReader.recognizeText(final, nil)
        let latency = (Self.uptime - ocrStart) * 1000
        print(String(format: "SCENE Vision first read %.1f ms, %+.2f MiB after OCR", latency, Self.footprint() - baseline))
        #expect(result.contains("8029"))
        #expect(initial.id != final.id)
        b.clear()
        try await stream.stopCapture()
        running = false
        #expect(b.footprint.count == 0)
        try await Task.sleep(for: .milliseconds(250))
        #expect(b.footprint.bytes == 0)
    }

    /// An always-reproducible fallback when the Mac is locked. The test uses
    /// production frame ownership, down-stream processing and real Apple Vision.
    private func makePixels(shade: CGFloat, text: String) throws -> CVPixelBuffer {
        var buffer: CVPixelBuffer?
        let status = CVPixelBufferCreate(nil, 1440, 810, kCVPixelFormatType_32BGRA, nil, &buffer)
        try #require(status == kCVReturnSuccess)
        let pixels = try #require(buffer)
        CVPixelBufferLockBaseAddress(pixels, [])
        defer { CVPixelBufferUnlockBaseAddress(pixels, []) }
        let info = CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedFirst.rawValue).union(.byteOrder32Little)
        let c = try #require(CGContext(data: CVPixelBufferGetBaseAddress(pixels), width: 1440, height: 810,
                                     bitsPerComponent: 8, bytesPerRow: CVPixelBufferGetBytesPerRow(pixels),
                                     space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: info.rawValue))
        c.setFillColor(gray: shade, alpha: 1)
        c.fill(CGRect(x: 0, y: 0, width: 1440, height: 810))
        let font = CTFontCreateWithName("Helvetica" as CFString, 42, nil)
        let attributes: [NSAttributedString.Key: Any] = [
            .init(kCTFontAttributeName as String): font,
            .init(kCTForegroundColorAttributeName as String): CGColor(gray: 0, alpha: 1)
        ]
        for (i, line) in ["SKYDRIVE", "Проверка окна", text].enumerated() {
            c.textPosition = CGPoint(x: 130, y: 605 - i * 110)
            CTLineDraw(CTLineCreateWithAttributedString(NSAttributedString(string: line, attributes: attributes)), c)
        }
        return pixels
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["SKYDRIVE_SCENE_SYNTHETIC"] == "1"))
    func generatedFrames() async throws {
        let scope = SceneScope(pid: getpid(), windowID: 1, titleID: 0,
                               frame: CGRect(x: 0, y: 0, width: 1440, height: 810))
        let b = SceneBuffer()
        let white = try makePixels(shade: 1.0, text: "Ошибка 7428")
        let gray = try makePixels(shade: 0.74, text: "Готово 8029")
        let sink = SceneStream(scope: scope, buffer: b, stillAllowed: { $0 == scope }, ended: { _,_ in })
        let before = Self.footprint()
        var maxGrowth = 0.0
        var latencies = [Double]()
        let startCPU = Self.cpu()
        for index in 0..<300 {
            let start = Self.uptime
            let frame = (index / 18).isMultiple(of: 2) ? white : gray
            autoreleasepool { sink.receive(frame, at: Double(index) / 6) }
            latencies.append(1000 * (Self.uptime - start))
            maxGrowth = max(maxGrowth, Self.footprint() - before)
            try #require(b.footprint.bytes <= SceneBuffer.maxBytes && b.footprint.count <= SceneBuffer.maxFrames)
        }
        let cpuMs = (Self.cpu() - startCPU) * 1000 / 300
        let ms = latencies.sorted()
        let sid = sink.revision
        print(String(format: "SCENE generated 1440x810 x300 median %.3f ms p95 %.3f ms, CPU %.3f ms/frame, %+.2f MiB sampled peak, buffer %.2f MiB",
                     ms[149], ms[284], cpuMs, maxGrowth, Double(b.footprint.bytes) / 1048576))

        sink.receive(gray, at: 51)
        let current = try #require(b.read(scope: scope, at: 51))
        let recognitions = Guarded(0)
        let reader = SceneReader(buffer: b, focus: { .window(scope) }, clock: { 51 },
                                 cursor: { CGPoint(x: 285, y: 409) }, label: { _,_ in nil },
                                 recognize: { frame, crop in
            recognitions.withLock { $0 += 1 }
            return try await SceneReader.recognizeText(frame, crop)
        }, snapshot: { _ in throw CancellationError() })
        let begin = Self.uptime
        let text = try await reader.read(.current)
        let after = Self.uptime
        #expect(text.contains("8029"))
        let second = try await reader.read(.current)
        let cached = Self.uptime
        #expect(second == text && recognitions.withLock { $0 } == 1)
        let part = try await reader.read(.pointer)
        let near = Self.uptime
        #expect(part.contains("8029") && !part.contains("SKYDRIVE"))
        let changes = try await reader.read(.changes)
        #expect(changes.contains("7428") && changes.contains("8029"))
        #expect(recognitions.withLock { $0 } == 3)
        #expect(current.revision == sid)
        print(String(format: "SCENE Vision first %.1f ms, cached %.3f ms, pointer %.1f ms, %+.2f MiB after OCR",
                     1000 * (after - begin), 1000 * (cached - after), 1000 * (near - cached),
                     Self.footprint() - before))
        b.clear()
        #expect(b.footprint.bytes == 0 && !b.accepts(sid))
    }
}

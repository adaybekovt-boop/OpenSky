import CoreGraphics
import Foundation

/// A scene belongs to one visible window. Only an ephemeral discriminator survives
/// a title check. Neither a window title nor pixels are written to defaults or logs.
struct SceneScope: Equatable, Sendable {
    let pid: pid_t
    let windowID: CGWindowID
    let titleID: Int
    let frame: CGRect

    func imageRect(around point: CGPoint, width: Int, height: Int) -> CGRect? {
        guard frame.contains(point), width > 0, height > 0, !frame.isEmpty else { return nil }
        let sx = CGFloat(width) / frame.width, sy = CGFloat(height) / frame.height
        let x = (point.x - frame.minX) * sx, y = (point.y - frame.minY) * sy
        let crop = CGRect(x: x - 230 * sx, y: y - 62 * sy, width: 460 * sx, height: 124 * sy)
        return crop.integral.intersection(CGRect(x: 0, y: 0, width: width, height: height))
    }
}

struct SceneRate: Equatable, Sendable {
    let fps: Int
    let seconds: Int
    let longSide: Int

    /// On a static screen ScreenCaptureKit supplies idle events. These are upper bounds.
    static func choose(level: LoadGovernor.Level, active: Bool, fullscreen: Bool, moving: Bool) -> SceneRate? {
        guard level != .minimal, active || !fullscreen else { return nil }
        if level == .light {
            return SceneRate(fps: active ? 3 : 1, seconds: active ? 1 : 2, longSide: 1280)
        }
        if active { return SceneRate(fps: 6, seconds: 1, longSide: 1440) }
        return SceneRate(fps: 1, seconds: moving ? 2 : 1, longSide: 1440)
    }

    func size(for frame: CGRect) -> CGSize {
        let factor = min(1.5, CGFloat(longSide) / max(1, max(frame.width, frame.height)))
        return CGSize(width: max(2, Int(frame.width * factor) / 2 * 2),
                      height: max(2, Int(frame.height * factor) / 2 * 2))
    }
}

/// CGImage has immutable storage here. The stream's CVPixelBuffer is never retained.
/// Every frame owns its data, so the WindowServer can recycle IOSurfaces immediately.
struct SceneFrame: @unchecked Sendable {
    let scope: SceneScope
    let image: CGImage
    let time: TimeInterval
    let id: UInt64
    let revision: UInt64
    var bytes: Int { image.bytesPerRow * image.height }
}

/// The only cross-thread bridge between the capture callback and command execution.
/// No reference to a provider, the execution engine, the network or a file store.
final class SceneBuffer: Sendable {
    static let shared = SceneBuffer()
    static let historySeconds: TimeInterval = 20
    static let maxBytes = 20 * 1024 * 1024
    static let maxFrames = 4

    private struct State {
        var revision: UInt64 = 0
        var scope: SceneScope?
        var current: SceneFrame?
        // An extra reference to the same immutable CFData backing current.image.
        // It lets us compare an identical frame without making another allocation.
        var currentPixels: CFData?
        var previous: [SceneFrame] = []
        var sequence: UInt64 = 0
        var lastHeartbeat: TimeInterval = 0
        var nextArchive: TimeInterval = 0
        var signature: [UInt8] = []
        var motionCount = 0
        var movingUntil: TimeInterval = 0
        var text: [UInt64: String] = [:]
        var pending: [UUID: Task<String, Error>] = [:]
        var bytes: Int { (current?.bytes ?? 0) + previous.reduce(0) { $0 + $1.bytes } }

        mutating func prune(at now: TimeInterval) {
            while let first = previous.first, now - first.time > SceneBuffer.historySeconds {
                text.removeValue(forKey: previous.removeFirst().id)
            }
            // A silent/suspended stream is not evidence that a window is still current.
            if current != nil, now - lastHeartbeat > SceneBuffer.historySeconds {
                current = nil
                currentPixels = nil
                text.removeAll(keepingCapacity: false)
                signature = []
                motionCount = 0
            }
            while !previous.isEmpty && (previous.count >= SceneBuffer.maxFrames || bytes > SceneBuffer.maxBytes) {
                text.removeValue(forKey: previous.removeFirst().id)
            }
        }
    }
    private let state = Guarded(State())

    @discardableResult
    func begin(_ scope: SceneScope) -> UInt64 {
        reset(scope: scope, ifRevision: nil)
    }

    /// Discarding an old stream cannot clear a new one's data. Conversely, a late
    /// callback cannot insert an old image back after the user turns capture off.
    func clear(ifRevision revision: UInt64? = nil) {
        _ = reset(scope: nil, ifRevision: revision)
    }

    private func reset(scope: SceneScope?, ifRevision revision: UInt64?) -> UInt64 {
        let (token, pending) = state.withLock { s -> (UInt64, [UUID: Task<String, Error>]) in
            guard revision == nil || s.revision == revision else { return (s.revision, [:]) }
            let work = s.pending
            s = State(revision: s.revision &+ 1, scope: scope)
            return (s.revision, work)
        }
        // Cancellation handlers may resume a caller which will recheck the
        // revision. Never run them while holding the pixel buffer lock.
        for task in pending.values { task.cancel() }
        return token
    }

    /// Per user request only. Disabling, changing windows and memory pressure
    /// also cancel a Vision request which still holds a reference to old pixels.
    func whileCurrent(_ revision: UInt64, operation: @escaping @Sendable () async throws -> String) async throws -> String {
        try Task.checkCancellation()
        if revision == 0 { return try await operation() } // explicit, one-shot capture
        let id = UUID()
        let task: Task<String, Error>? = state.withLock { s in
            guard s.revision == revision, s.scope != nil else { return nil }
            let job = Task { try Task.checkCancellation(); return try await operation() }
            s.pending[id] = job
            return job
        }
        guard let task else { throw CancellationError() }
        defer { state.withLock { $0.pending[id] = nil } }
        return try await withTaskCancellationHandler {
            let result = try await task.value
            try Task.checkCancellation()
            guard accepts(revision) else { throw CancellationError() }
            return result
        } onCancel: { task.cancel() }
    }

    func accepts(_ revision: UInt64) -> Bool {
        state.withLock { $0.revision == revision && $0.scope != nil }
    }

    func heartbeat(revision: UInt64, at now: TimeInterval) {
        state.withLock { s in
            guard s.revision == revision, s.scope != nil else { return }
            s.prune(at: now)
            s.lastHeartbeat = max(now, s.lastHeartbeat)
        }
    }

    func prune(at now: TimeInterval) {
        state.withLock { $0.prune(at: now) }
    }

    /// Only exact matches may reuse OCR. An edit smaller than the luminance
    /// grid still replaces the frame. The bulk compare runs outside the lock.
    func reuseIfIdentical(_ base: UnsafeRawPointer, width: Int, height: Int, stride: Int,
                          revision: UInt64, at now: TimeInterval) -> Bool {
        let previous: (CFData, UInt64)? = state.withLock { s in
            guard revision == s.revision, let data = s.currentPixels, let frame = s.current,
                  frame.image.width == width, frame.image.height == height,
                  frame.image.bytesPerRow == stride, CFDataGetLength(data) == frame.bytes,
                  now >= s.lastHeartbeat, now - s.lastHeartbeat <= Self.historySeconds else { return nil }
            return (data, frame.id)
        }
        guard let (data, id) = previous, let bytes = CFDataGetBytePtr(data),
              memcmp(bytes, base, CFDataGetLength(data)) == 0 else { return false }
        return state.withLock { s in
            guard s.revision == revision, s.current?.id == id, now >= s.lastHeartbeat else { return false }
            s.lastHeartbeat = now
            s.prune(at: now)
            return true
        }
    }

    /// Sample a coarse luminance grid to distinguish scene changes from a caret.
    /// This controls *history* only. Current pixels always include small text edits.
    static func signature(base: UnsafeRawPointer, width: Int, height: Int, stride: Int) -> [UInt8] {
        guard width > 0, height > 0, stride >= width * 4 else { return [] }
        var values = [UInt8]()
        let columns = 96, rows = 60
        values.reserveCapacity(columns * rows)
        for row in 0..<rows {
            let y = (row * 2 + 1) * height / (2 * rows)
            let p = base.advanced(by: y * stride).assumingMemoryBound(to: UInt8.self)
            for col in 0..<columns {
                let x = ((col * 2 + 1) * width / (2 * columns)) * 4
                values.append(UInt8((Int(p[x]) + 2 * Int(p[x + 1]) + Int(p[x + 2])) / 4))
            }
        }
        return values
    }

    @discardableResult
    func insert(_ image: CGImage, signature: [UInt8], revision: UInt64, at now: TimeInterval, storage: CFData? = nil) -> Bool {
        guard image.bytesPerRow > 0, image.height <= Self.maxBytes / image.bytesPerRow else { return false }
        return state.withLock { s in
            guard revision == s.revision, let scope = s.scope, now >= s.lastHeartbeat else { return false }
            if let old = s.current {
                var delta = 0
                for i in 0..<min(s.signature.count, signature.count) {
                    if abs(Int(s.signature[i]) - Int(signature[i])) >= 22 { delta += 1 }
                }
                // A short error banner can be far smaller than the whole window.
                // Keep a few changed samples as a floor against a blinking caret.
                let bigChange = !signature.isEmpty && delta >= min(signature.count, max(4, signature.count / 800))
                let moving = !signature.isEmpty && delta * 3 >= signature.count && now - old.time < 2.5
                s.motionCount = moving ? min(5, s.motionCount + 1) : 0
                if s.motionCount >= 3 { s.movingUntil = now + 6 }
                // An unchanged scene may have been visible for minutes. Its last
                // visible moment matters more than the time the pixels were produced.
                if bigChange && now >= s.nextArchive && now >= s.movingUntil &&
                    now - s.lastHeartbeat <= Self.historySeconds {
                    s.previous.append(SceneFrame(scope: scope, image: old.image, time: s.lastHeartbeat,
                                                 id: old.id, revision: revision))
                    s.nextArchive = now + 1.5
                } else {
                    s.text.removeValue(forKey: old.id)
                }
            }
            s.sequence &+= 1
            s.current = SceneFrame(scope: scope, image: image, time: now, id: s.sequence, revision: revision)
            s.currentPixels = storage
            s.lastHeartbeat = now
            s.signature = signature
            s.prune(at: now)
            return true
        }
    }

    func read(scope: SceneScope, previous: Bool = false, at now: TimeInterval, maxAge: TimeInterval = 2.5) -> SceneFrame? {
        state.withLock { s in
            guard s.scope == scope, now >= s.lastHeartbeat else { return nil }
            s.prune(at: now)
            if previous { return s.previous.last }
            return now - s.lastHeartbeat <= maxAge ? s.current : nil
        }
    }

    func text(for frame: SceneFrame) -> String? {
        state.withLock { s in
            guard s.revision == frame.revision else { return nil }
            return s.text[frame.id]
        }
    }

    func remember(_ text: String, for frame: SceneFrame) {
        state.withLock { s in
            guard frame.revision == s.revision,
                  frame.id == s.current?.id || s.previous.contains(where: { $0.id == frame.id }) else { return }
            s.text[frame.id] = String(text.prefix(8000))
        }
    }

    func isMoving(at now: TimeInterval) -> Bool { state.withLock { $0.movingUntil > now } }
    var footprint: (bytes: Int, count: Int) {
        state.withLock { ($0.bytes, $0.previous.count + ($0.current == nil ? 0 : 1)) }
    }
}

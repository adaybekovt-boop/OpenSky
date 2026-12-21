import CoreGraphics
import Foundation
@preconcurrency import ScreenCaptureKit

extension SceneFocus {
    func requireWindow() throws -> SceneScope {
        switch self {
        case .window(let scope): return scope
        case .asleep: throw HandError.actionFailed("Экран заблокирован или выключен")
        case .permission: throw HandError.permissionRequired("Запись экрана")
        case .shielded: throw HandError.actionFailed("Это окно защищено от чтения")
        case .unavailable: throw HandError.actionFailed("Откройте окно, которое нужно прочитать")
        }
    }
}

/// The crop can be asymmetric near a window edge. The pointer is mapped into
/// Vision's lower-left coordinate space, even on a secondary display.
struct PointerCrop: Equatable, Sendable {
    let rect: CGRect
    let target: CGPoint

    init?(frame: SceneFrame, position: CGPoint) {
        let scope = frame.scope, w = frame.image.width, h = frame.image.height
        guard let rect = scope.imageRect(around: position, width: w, height: h),
              !rect.isEmpty else { return nil }
        self.rect = rect
        self.target = CGPoint(x: (position.x - scope.frame.minX) * CGFloat(w) / scope.frame.width - rect.minX,
                              y: rect.maxY - (position.y - scope.frame.minY) * CGFloat(h) / scope.frame.height)
    }

    func nearest(_ lines: [OCRLine]) -> String {
        func distance(_ line: OCRLine) -> CGFloat {
            let r = line.box
            let dx = max(0, abs(r.midX * rect.width - target.x) - r.width * rect.width / 2)
            let dy = max(0, abs(r.midY * rect.height - target.y) - r.height * rect.height / 2)
            return dx + 3 * dy
        }
        return lines.lazy.filter { $0.confidence >= 0.35 }.min { distance($0) < distance($1) }?.text ?? ""
    }
}

/// Reads are requested by an explicit command. No OCR runs on incoming frames.
/// Neither the buffer nor this reader has a provider or performs network I/O.
struct SceneReader: Sendable {
    let buffer: SceneBuffer
    let focus: @Sendable () -> SceneFocus
    let clock: @Sendable () -> TimeInterval
    let cursor: @Sendable () -> CGPoint?
    let label: @Sendable (CGPoint, SceneScope) throws -> String?
    let recognize: @Sendable (SceneFrame, PointerCrop?) async throws -> String
    let snapshot: @Sendable (SceneScope) async throws -> SceneFrame

    static let live = SceneReader(buffer: .shared, focus: { SceneFocus.current() },
                                  clock: { ProcessInfo.processInfo.systemUptime },
                                  cursor: { CGEvent(source: nil)?.location },
                                  label: { try PointerLabel.read(at: $0, scope: $1) },
                                  recognize: recognizeText, snapshot: capture)

    private static func capture(_ scope: SceneScope) async throws -> SceneFrame {
        let image = try await ScreenCapture.captureWindow(scope, maxSide: 2048)
        return SceneFrame(scope: scope, image: image, time: ProcessInfo.processInfo.systemUptime, id: 0, revision: 0)
    }

    static func recognizeText(_ frame: SceneFrame, _ region: PointerCrop?) async throws -> String {
        let image: CGImage
        if let region {
            guard let cropped = frame.image.cropping(to: region.rect) else {
                throw HandError.actionFailed("Поместите указатель в активное окно")
            }
            image = cropped
        } else { image = frame.image }
        let lines = try await ScreenOCR.recognize(image)
        if let region { return region.nearest(lines) }
        return OCRLayout.readingOrder(lines)
    }

    private func verify(_ scope: SceneScope, frame: SceneFrame? = nil) throws {
        try Task.checkCancellation()
        guard focus() == .window(scope) else {
            if let frame, frame.revision != 0 { buffer.clear(ifRevision: frame.revision) }
            throw HandError.actionFailed("Окно изменилось. Повторите вопрос")
        }
        if let frame, frame.revision != 0, !buffer.accepts(frame.revision) {
            throw HandError.actionFailed("Наблюдение приостановлено")
        }
    }

    private func text(_ frame: SceneFrame, point: CGPoint? = nil) async throws -> String {
        try Task.checkCancellation()
        if point == nil, let value = buffer.text(for: frame) { return value }
        let region = point.flatMap { PointerCrop(frame: frame, position: $0) }
        if point != nil && region == nil { throw HandError.actionFailed("Поместите указатель в активное окно") }
        let value = try await buffer.whileCurrent(frame.revision) { [recognize] in
            try await recognize(frame, region)
        }
        try verify(frame.scope, frame: frame)
        if point == nil && frame.revision != 0 { buffer.remember(value, for: frame) }
        return value
    }

    func read(_ target: SceneRequest.Target) async throws -> String {
        try Task.checkCancellation()
        let scope = try focus().requireWindow()
        var point: CGPoint?
        if target == .pointer {
            guard let location = cursor(), scope.frame.contains(location) else {
                throw HandError.actionFailed("Поместите указатель в активное окно")
            }
            if let name = try label(location, scope) {
                try verify(scope)
                return name
            }
            point = location
        }

        let now = clock()
        if target == .previous || target == .changes {
            guard let old = buffer.read(scope: scope, previous: true, at: now) else {
                throw HandError.actionFailed("Нет предыдущего кадра этого окна. Включите зрение и дождитесь изменения экрана")
            }
            let current = buffer.read(scope: scope, at: now, maxAge: SceneBuffer.historySeconds)
            let before = try await text(old)
            try verify(scope, frame: old)
            if target == .previous { return before }
            guard let current, current.revision == old.revision else {
                throw HandError.actionFailed("Текущий кадр недоступен")
            }
            let after = try await text(current)
            try verify(scope, frame: current)
            return SceneRequest.difference(previous: before, current: after)
        }

        if let frame = buffer.read(scope: scope, at: now, maxAge: 1.35) {
            let ready = try await text(frame, point: point)
            try verify(scope, frame: frame)
            if !ready.isEmpty { return ready }
        }
        // Explicit questions also work with monitoring off. A one-shot capture is
        // bound to exactly the same window and never widens to the whole desktop.
        let frame = try await snapshot(scope)
        guard frame.scope == scope else { throw HandError.actionFailed("Окно изменилось") }
        try verify(scope)
        let answer = try await text(frame, point: point)
        try verify(scope)
        return answer
    }
}

extension ScreenCapture {
    /// Recheck the requested window on both sides of the asynchronous system call.
    static func captureWindow(_ scope: SceneScope, maxSide: Int) async throws -> CGImage {
        try Task.checkCancellation()
        guard SceneFocus.current() == .window(scope) else { throw HandError.actionFailed("Окно изменилось или защищено") }
        let list = try await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: true)
        guard let window = list.windows.first(where: { $0.windowID == scope.windowID }),
              window.owningApplication?.processID == scope.pid, window.isOnScreen, window.windowLayer == 0,
              SceneFocus.current() == .window(scope) else { throw HandError.actionFailed("Окно недоступно") }
        let config = SceneStream.configuration(scope: scope, rate: SceneRate(fps: 1, seconds: 1, longSide: maxSide))
        let filter = SCContentFilter(desktopIndependentWindow: window)
        let image = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config)
        try Task.checkCancellation()
        guard SceneFocus.current() == .window(scope) else { throw HandError.actionFailed("Окно изменилось или защищено") }
        return image
    }
}

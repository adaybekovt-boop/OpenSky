import CoreGraphics
import ApplicationServices
import Foundation
import Vision

/// Apple Vision reads Russian and English locally. Only an explicit explanation
/// or the model's screen_ocr tool receives the redacted text of a current view.
struct ScreenOCROps: OperationHandler {
    let ops = ["screen.ocr"]

    func tier(of op: OpCall) -> HandTier { .screenshotModel }

    func preflight(_ op: OpCall, context ctx: ExecContext) async throws -> OpPreflight {
        if op["scene"] == SceneRequest.Target.pointer.rawValue, AXIsProcessTrusted() { return .proceed }
        if let raw = op["scene"], let target = SceneRequest.Target(rawValue: raw),
           target == .previous || target == .changes {
            // A history question must never start capture or a permission prompt.
            // The reader still verifies the active scope and current TCC access.
            return .proceed
        }
        let st = await PermissionCenter.shared.ensure(.screenRecording, reason: "Читать текст с экрана", events: ctx.events)
        if st != .granted { return .refuse("Нужна «Запись экрана»: включите её в Системных настройках и повторите") }
        return .proceed
    }

    static func sceneAnswer(_ text: String, target: SceneRequest.Target, toModel: Bool) -> HandActionResult {
        let model = toModel && (target == .current || target == .pointer)
        let empty = text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        var result = HandActionResult(tier: .screenshotModel, summary: empty ? "Текста не видно" : "Прочитано локально",
                                      detail: model && !empty ? Secrets.redact(text) : nil,
                                      reply: empty ? "Текста не видно" : model ? nil : String(text.prefix(1200)))
        result.keepNote = !model || empty
        return result
    }

    func perform(_ op: OpCall, context ctx: ExecContext) async throws -> HandActionResult {
        try Task.checkCancellation()
        ctx.markFirst()
        if let value = op["scene"], let target = SceneRequest.Target(rawValue: value) {
            if (target == .previous || target == .changes) && SceneBuffer.shared.footprint.count < 2 {
                return Self.sceneAnswer("Нет предыдущего кадра. Включите «Зрение» и дождитесь изменения в этом окне.",
                                        target: target, toModel: false)
            }
            if target == .pointer && !CGPreflightScreenCaptureAccess() {
                if let name = try PointerLabel.withoutCapture() {
                    return Self.sceneAnswer(name, target: target, toModel: op["answer"] == "model")
                }
                guard await PermissionCenter.shared.ensure(.screenRecording, reason: "Прочитать фрагмент под курсором",
                                                           events: ctx.events) == .granted else {
                    throw HandError.permissionRequired("Запись экрана")
                }
            }
            let text = try await SceneReader.live.read(target)
            try Task.checkCancellation()
            return Self.sceneAnswer(text, target: target, toModel: op["answer"] == "model")
        }
        ctx.events?.emit(.overlaySuspended(true))
        let shot: (image: CGImage, frame: CGRect)
        do {
            try await Task.sleep(for: .milliseconds(80))         // the overlay needs a moment to step aside
            shot = try await ScreenCapture.captureImage(maxSide: 2400)
        } catch {
            ctx.events?.emit(.overlaySuspended(false))
            throw error
        }
        ctx.events?.emit(.overlaySuspended(false))
        let lines = try await ScreenOCR.recognize(shot.image, fast: op.args["fast"] == "1")
        let text = Secrets.redact(OCRLayout.readingOrder(lines))
        return HandActionResult(tier: .screenshotModel, summary: "Прочитано с экрана: \(lines.count) строк", detail: text.isEmpty ? "(текста не видно)" : text)
    }
}

enum ScreenOCR {
    /// CGImage is not marked Sendable: the picture crosses to a background queue and is never changed.
    private struct ImageBox: @unchecked Sendable { let image: CGImage }

    private static let queue = DispatchQueue(label: "SkyDrive.vision.ocr", qos: .userInitiated,
                                              autoreleaseFrequency: .workItem)

    /// Cancellation and Vision completion race for the same continuation. The
    /// winner releases the caller immediately, even while Vision is loading.
    final class ReadJob: Sendable {
        typealias Continuation = CheckedContinuation<[OCRLine], Error>
        private struct State {
            var cancelled = false
            var continuation: Continuation?
            var request: VNRecognizeTextRequest?
        }
        private let state = Guarded(State())

        func start(_ continuation: Continuation) -> Bool {
            let accepted = state.withLock { s in
                guard !s.cancelled else { return false }
                s.continuation = continuation
                return true
            }
            if !accepted { continuation.resume(throwing: CancellationError()) }
            return accepted
        }

        func attach(_ request: VNRecognizeTextRequest) -> Bool {
            state.withLock { s in
                guard !s.cancelled, s.continuation != nil else { return false }
                s.request = request
                return true
            }
        }

        func cancel() {
            let (continuation, request) = state.withLock { s in
                let old = (s.continuation, s.request)
                s = State(cancelled: true)
                return old
            }
            continuation?.resume(throwing: CancellationError())
            request?.cancel()
        }

        func finish(_ result: Result<[OCRLine], Error>) {
            let continuation = state.withLock { s in
                defer { s.continuation = nil; s.request = nil }
                return s.continuation
            }
            continuation?.resume(with: result)
        }
    }

    static func recognize(_ cgImage: CGImage, fast: Bool = false) async throws -> [OCRLine] {
        try Task.checkCancellation()
        let box = ImageBox(image: cgImage)
        let job = ReadJob()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                guard job.start(continuation) else { return }
                queue.async {
                    let request = VNRecognizeTextRequest()
                    request.recognitionLevel = fast ? .fast : .accurate
                    request.recognitionLanguages = ["ru-RU", "en-US"]
                    request.usesLanguageCorrection = !fast
                    guard job.attach(request) else { return }
                    do {
                        try VNImageRequestHandler(cgImage: box.image, options: [:]).perform([request])
                        let lines: [OCRLine] = (request.results ?? []).compactMap { observation in
                            guard let best = observation.topCandidates(1).first else { return nil }
                            return OCRLine(text: best.string, box: observation.boundingBox, confidence: best.confidence)
                        }
                        job.finish(.success(lines))
                    } catch {
                        job.finish(.failure(HandError.actionFailed("Не удалось прочитать текст с экрана: \(error.localizedDescription)")))
                    }
                }
            }
        } onCancel: {
            job.cancel()
        }
    }
}

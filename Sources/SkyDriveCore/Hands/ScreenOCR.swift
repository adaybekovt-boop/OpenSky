import CoreGraphics
import Foundation
import Vision

/// Text on the screen, read locally by Apple Vision (Russian and English). Nothing leaves the Mac; the model gets
/// plain text instead of a picture, so text-only models can «see» too.
struct ScreenOCROps: OperationHandler {
    let ops = ["screen.ocr"]

    func tier(of op: OpCall) -> HandTier { .screenshotModel }

    func preflight(_ op: OpCall, context ctx: ExecContext) async throws -> OpPreflight {
        let st = await PermissionCenter.shared.ensure(.screenRecording, reason: "Читать текст с экрана", events: ctx.events)
        if st != .granted { return .refuse("Нужна «Запись экрана»: включите её в Системных настройках и повторите") }
        return .proceed
    }

    func perform(_ op: OpCall, context ctx: ExecContext) async throws -> HandActionResult {
        try Task.checkCancellation()
        ctx.markFirst()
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
        let text = OCRLayout.readingOrder(lines)
        return HandActionResult(tier: .screenshotModel, summary: "Прочитано с экрана: \(lines.count) строк", detail: text.isEmpty ? "(текста не видно)" : text)
    }
}

enum ScreenOCR {
    /// CGImage is not marked Sendable: the picture crosses to a background queue and is never changed.
    private struct ImageBox: @unchecked Sendable { let image: CGImage }

    static func recognize(_ cgImage: CGImage, fast: Bool = false) async throws -> [OCRLine] {
        let box = ImageBox(image: cgImage)
        return try await withCheckedThrowingContinuation { (cont: CheckedContinuation<[OCRLine], Error>) in
            DispatchQueue.global(qos: .userInitiated).async {
                let image = box.image
                let request = VNRecognizeTextRequest()
                request.recognitionLevel = fast ? .fast : .accurate
                request.recognitionLanguages = ["ru-RU", "en-US"]
                request.usesLanguageCorrection = !fast
                let handler = VNImageRequestHandler(cgImage: image, options: [:])
                do {
                    try handler.perform([request])
                    let found = request.results ?? []
                    let lines: [OCRLine] = found.compactMap { obs in
                        guard let best = obs.topCandidates(1).first else { return nil }
                        return OCRLine(text: best.string, box: obs.boundingBox, confidence: best.confidence)
                    }
                    cont.resume(returning: lines)
                } catch {
                    cont.resume(throwing: HandError.actionFailed("Не удалось прочитать текст с экрана: \(error.localizedDescription)"))
                }
            }
        }
    }
}

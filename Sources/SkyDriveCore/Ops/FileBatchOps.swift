import AppKit
import Foundation
import ImageIO
import PDFKit

/// Local actions on what is selected in Finder, without a model: «переименуй по дате», «конвертируй в PNG», «объедини PDF»,
/// «сожми в архив». Each takes an optional `paths` argument (one path per line) instead of the Finder selection, which is how
/// the tests run them on a temporary folder. Each one writes an undo record: what was created goes to the Trash, a rename goes back.
extension FileOps {
    /// Tier of a batch operation: the Finder selection is read with a script, an explicit list needs none.
    static func batchTier(_ op: OpCall) -> HandTier {
        FileNaming.paths(from: op.args["paths"] ?? "").isEmpty ? .appScript : .urlAndWorkspace
    }

    /// The files a batch command works on: the `paths` argument when it is given, else the Finder selection (by name, as a person counts).
    func batchTargets(_ op: OpCall, _ ctx: ExecContext) async throws -> [String] {
        let given = FileNaming.paths(from: op.args["paths"] ?? "")
        if !given.isEmpty { return given.map { OpArgs.expandHome($0) } }
        let list = try await selection(ctx)
        guard !list.isEmpty else { throw HandError.actionFailed("В Finder ничего не выбрано") }
        return FileNaming.naturalOrder(list)
    }

    /// What «отмени» does with files a command made: they go to the Trash (never deleted for good).
    static func trashRecord(title: String, paths: [String]) -> UndoRecord? {
        guard !paths.isEmpty else { return nil }
        return UndoRecord(title: title, inverse: [OpCall("fs.trash_paths", ["paths": paths.joined(separator: "\n")])])
    }

    func performBatch(_ op: OpCall, context ctx: ExecContext) async throws -> HandActionResult {
        switch op.name {
        case "fs.rename_by_date": return try await renameByDate(op, ctx)
        case "fs.convert_images": return try await convertImages(op, ctx)
        case "fs.merge_pdfs": return try await mergePDFs(op, ctx)
        case "fs.compress_selected": return try await compress(op, ctx)
        case "fs.trash_paths": return try trashPaths(op, ctx)
        default: throw HandError.unsupported("Неизвестная операция \(op.name)")
        }
    }

    // MARK: rename by date

    private func renameByDate(_ op: OpCall, _ ctx: ExecContext) async throws -> HandActionResult {
        let fm = FileManager.default
        let found = try await batchTargets(op, ctx).filter { fm.fileExists(atPath: $0) }
        guard !found.isEmpty else { throw HandError.actionFailed("Выбранных файлов уже нет на месте") }
        var items: [(path: String, created: Date)] = []
        var failed: [String] = []
        for path in found {
            let values = try? URL(fileURLWithPath: path).resourceValues(forKeys: [.creationDateKey, .contentModificationDateKey])
            if let date = values?.creationDate ?? values?.contentModificationDate {
                items.append((path: path, created: date))
            } else {
                failed.append(FileNaming.lastComponent(path))
            }
        }
        let plan = FileNaming.renamePlan(items) { fm.fileExists(atPath: $0) }
        ctx.markFirst()
        var moves: [(from: String, to: String)] = []        // new name → old name: what «отмени» does
        for r in plan.renames {
            if Task.isCancelled { break }
            do {
                try fm.moveItem(atPath: r.from, toPath: r.to)
                moves.append((from: r.to, to: r.from))
            } catch {
                failed.append(FileNaming.lastComponent(r.from))
            }
        }
        if moves.isEmpty, !failed.isEmpty {
            throw HandError.actionFailed("Не удалось переименовать: \(FileNaming.names(failed))")
        }
        let text = FileNaming.renameSummary(done: moves.count, skipped: plan.skipped.count, failed: failed)
        return HandActionResult(tier: Self.batchTier(op), summary: text, detail: moves.map { $0.from }.joined(separator: "\n"), reply: text)
            .withUndo(moves.isEmpty ? nil : Self.restoreRecord(title: "Переименовано по дате: \(moves.count)", moves: moves))
    }

    // MARK: convert images

    /// True when this Mac's ImageIO can write the format (WebP is not on every macOS).
    static func canWrite(_ format: FileNaming.ImageFormat) -> Bool {
        let ids = (CGImageDestinationCopyTypeIdentifiers() as? [String]) ?? []
        return ids.contains { $0.lowercased() == format.uti }
    }

    private func convertImages(_ op: OpCall, _ ctx: ExecContext) async throws -> HandActionResult {
        let format = FileNaming.ImageFormat.parse(op.args["format"] ?? "png") ?? .png
        guard Self.canWrite(format) else {
            let others = FileNaming.ImageFormat.allCases.filter { $0 != format && Self.canWrite($0) }.map(\.title)
            throw HandError.actionFailed("Эта версия macOS не умеет сохранять \(format.title)." + (others.isEmpty ? "" : " Могу в \(others.joined(separator: " или "))."))
        }
        let fm = FileManager.default
        let found = try await batchTargets(op, ctx).filter { fm.fileExists(atPath: $0) }
        let pictures = found.filter { FileNaming.isImage($0) }
        guard !pictures.isEmpty else { throw HandError.actionFailed("Среди выбранного нет картинок") }
        let todo = pictures.filter { !FileNaming.isAlready(format, $0) }
        guard !todo.isEmpty else { throw HandError.actionFailed("Выбранные картинки уже в \(format.title)") }
        ctx.markFirst()
        var created: [String] = []
        var failed: [String] = []
        var claimed = Set<String>()                       // lowercased paths given out in this run
        for path in todo {
            if Task.isCancelled { break }
            let dir = FileNaming.directory(of: path)
            let name = FileNaming.uniqueName(FileNaming.convertedName(FileNaming.lastComponent(path), to: format)) { candidate in
                let full = FileNaming.join(dir, candidate)
                return fm.fileExists(atPath: full) || claimed.contains(full.lowercased())
            }
            let dest = FileNaming.join(dir, name)
            claimed.insert(dest.lowercased())
            do {
                try Self.convertImage(at: path, to: dest, format: format)
                created.append(dest)
            } catch {
                try? fm.removeItem(atPath: dest)           // no half-written file is left beside the original
                failed.append(FileNaming.lastComponent(path))
            }
        }
        if created.isEmpty { throw HandError.actionFailed("Не удалось конвертировать: \(FileNaming.names(failed))") }
        let text = FileNaming.convertSummary(done: created.count, format: format, notImages: found.count - pictures.count,
                                             already: pictures.count - todo.count, failed: failed)
        return HandActionResult(tier: Self.batchTier(op), summary: text, detail: created.joined(separator: "\n"), reply: text)
            .withUndo(Self.trashRecord(title: "Конвертировано в \(format.title): \(created.count)", paths: created))
    }

    /// One picture into another format next to the original. The pixels come out upright; a JPEG gets a white background where the picture was see-through.
    static func convertImage(at path: String, to destination: String, format: FileNaming.ImageFormat) throws {
        guard let source = CGImageSourceCreateWithURL(URL(fileURLWithPath: path) as CFURL, nil), CGImageSourceGetCount(source) > 0 else {
            throw HandError.actionFailed("Не удалось прочитать картинку")
        }
        let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any]
        let orientation = (props?[kCGImagePropertyOrientation] as? NSNumber)?.intValue ?? 1
        var upright = false
        var image: CGImage?
        if orientation != 1,
           let w = (props?[kCGImagePropertyPixelWidth] as? NSNumber)?.intValue,
           let h = (props?[kCGImagePropertyPixelHeight] as? NSNumber)?.intValue {
            // Turned by ImageIO itself at the full size, so the result needs no orientation tag.
            let options: [CFString: Any] = [kCGImageSourceCreateThumbnailFromImageAlways: true,
                                            kCGImageSourceCreateThumbnailWithTransform: true,
                                            kCGImageSourceThumbnailMaxPixelSize: max(w, h)]
            image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
            upright = image != nil
        }
        if image == nil { image = CGImageSourceCreateImageAtIndex(source, 0, nil) }
        guard var picture = image else { throw HandError.actionFailed("Не удалось прочитать картинку") }
        if format == .jpeg, hasAlpha(picture), let flat = flattenedOnWhite(picture) { picture = flat }
        var out: [CFString: Any] = [:]
        if format != .png { out[kCGImageDestinationLossyCompressionQuality] = 0.9 }
        if !upright, orientation != 1 { out[kCGImagePropertyOrientation] = orientation }
        guard let dest = CGImageDestinationCreateWithURL(URL(fileURLWithPath: destination) as CFURL, format.uti as CFString, 1, nil) else {
            throw HandError.actionFailed("Не удалось создать \(format.title)")
        }
        CGImageDestinationAddImage(dest, picture, out as CFDictionary)
        guard CGImageDestinationFinalize(dest) else { throw HandError.actionFailed("Не удалось записать \(format.title)") }
    }

    private static func hasAlpha(_ image: CGImage) -> Bool {
        switch image.alphaInfo {
        case .none, .noneSkipFirst, .noneSkipLast: return false
        default: return true
        }
    }

    private static func flattenedOnWhite(_ image: CGImage) -> CGImage? {
        let space = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        guard let context = CGContext(data: nil, width: image.width, height: image.height, bitsPerComponent: 8, bytesPerRow: 0,
                                      space: space, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return nil }
        let rect = CGRect(x: 0, y: 0, width: image.width, height: image.height)
        context.setFillColor(red: 1, green: 1, blue: 1, alpha: 1)
        context.fill(rect)
        context.draw(image, in: rect)
        return context.makeImage()
    }

    // MARK: merge PDFs

    private func mergePDFs(_ op: OpCall, _ ctx: ExecContext) async throws -> HandActionResult {
        let fm = FileManager.default
        let found = try await batchTargets(op, ctx).filter { fm.fileExists(atPath: $0) }
        let pdfs = found.filter { FileNaming.isPDF($0) }
        guard !pdfs.isEmpty else { throw HandError.actionFailed("Среди выбранного нет PDF") }
        guard pdfs.count >= 2 else { throw HandError.actionFailed("Чтобы объединить, нужно хотя бы два PDF") }
        ctx.markFirst()
        let merged = PDFDocument()
        var used = 0
        var unreadable: [String] = []
        for path in pdfs {
            try Task.checkCancellation()
            guard let doc = PDFDocument(url: URL(fileURLWithPath: path)), !doc.isLocked, doc.pageCount > 0 else {
                unreadable.append(FileNaming.lastComponent(path))
                continue
            }
            for i in 0..<doc.pageCount {
                guard let page = doc.page(at: i) else { continue }
                merged.insert((page.copy() as? PDFPage) ?? page, at: merged.pageCount)
            }
            used += 1
        }
        guard used >= 2 else {
            throw HandError.actionFailed("Не открылись: \(FileNaming.names(unreadable)). Для объединения нужно два читаемых PDF")
        }
        let dir = FileNaming.directory(of: pdfs[0])
        let name = FileNaming.uniqueName(FileNaming.mergedPDFName) { fm.fileExists(atPath: FileNaming.join(dir, $0)) }
        let dest = FileNaming.join(dir, name)
        guard merged.write(to: URL(fileURLWithPath: dest)) else {
            try? fm.removeItem(atPath: dest)
            throw HandError.actionFailed("Не удалось сохранить «\(name)»")
        }
        let text = FileNaming.mergeSummary(pdfs: used, into: name, unreadable: unreadable)
        return HandActionResult(tier: Self.batchTier(op), summary: text, detail: dest, reply: text)
            .withUndo(Self.trashRecord(title: "Объединено в «\(name)»", paths: [dest]))
    }

    // MARK: archive

    private func compress(_ op: OpCall, _ ctx: ExecContext) async throws -> HandActionResult {
        let fm = FileManager.default
        let items = try await batchTargets(op, ctx).filter { fm.fileExists(atPath: $0) }
        guard let first = items.first else { throw HandError.actionFailed("Выбранных файлов уже нет на месте") }
        let dir = FileNaming.directory(of: first)
        let name = FileNaming.uniqueName(FileNaming.archiveName(for: items.map { FileNaming.lastComponent($0) })) {
            fm.fileExists(atPath: FileNaming.join(dir, $0))
        }
        let dest = FileNaming.join(dir, name)
        ctx.markFirst()
        let r: (status: Int32, stdout: String)
        if items.count == 1 {
            r = try await SystemOps.runProcess("/usr/bin/ditto", ["-c", "-k", "--sequesterRsrc", "--keepParent", first, dest], timeout: 900)
        } else {
            // ditto takes one source; several go through zip, named relative to their shared folder (the Finder selection always has one).
            let parents = Set(items.map { FileNaming.directory(of: $0) })
            let base = parents.count == 1 ? dir : "/"
            let names = items.map { parents.count == 1 ? "./" + FileNaming.lastComponent($0) : "." + $0 }
            r = try await SystemOps.runProcess("/usr/bin/zip", ["-r", "-y", "-q", dest] + names, timeout: 900, currentDirectory: base)
        }
        guard r.status == 0, fm.fileExists(atPath: dest) else {
            try? fm.removeItem(atPath: dest)
            throw HandError.actionFailed("Не удалось сжать")
        }
        let text = FileNaming.archiveSummary(items: items.count, into: name)
        return HandActionResult(tier: Self.batchTier(op), summary: text, detail: dest, reply: text)
            .withUndo(Self.trashRecord(title: "Архив «\(name)»", paths: [dest]))
    }

    // MARK: take back what a batch command made

    /// Exactly these paths go to the Trash (the inverse of the commands above). A file that is gone already counts as done.
    private func trashPaths(_ op: OpCall, _ ctx: ExecContext) throws -> HandActionResult {
        let paths = FileNaming.paths(from: op.args["paths"] ?? "")
        guard !paths.isEmpty else { throw HandError.actionFailed("Нечего убирать") }
        let fm = FileManager.default
        ctx.markFirst()
        var moved = 0
        var gone = 0
        var failed: [String] = []
        for path in paths {
            guard fm.fileExists(atPath: path) else { gone += 1; continue }
            do {
                try fm.trashItem(at: URL(fileURLWithPath: path), resultingItemURL: nil)
                moved += 1
            } catch {
                failed.append(FileNaming.lastComponent(path))
            }
        }
        if moved == 0, gone == 0 { throw HandError.actionFailed("Не удалось убрать в Корзину: \(FileNaming.names(failed))") }
        let text = moved == 0 ? "Этих файлов уже нет" : "В Корзине: \(moved)" + (failed.isEmpty ? "" : ". Не удалось: \(FileNaming.names(failed))")
        return HandActionResult(tier: .urlAndWorkspace, summary: text)
    }
}

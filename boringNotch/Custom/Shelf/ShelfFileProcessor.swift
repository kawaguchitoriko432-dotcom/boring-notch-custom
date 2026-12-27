//
//  ShelfFileProcessor.swift
//  boringNotch
//
//  Локальная офлайн-обработка файлов на полке (без нейросетей и без внешних бинарников):
//  - Универсальное сжатие: картинки (PNG/JPG/WEBP/HEIC/TIFF/BMP), PDF, DOCX, PPTX, видео (MP4/MOV/M4V)
//  - Конвертация картинок в JPG / PNG (включая HEIC и WEBP)
//  - Склейка нескольких картинок/сканов в один многостраничный PDF
//

import AppKit
import AVFoundation
import CoreGraphics
import Foundation
import ImageIO
import PDFKit
import UniformTypeIdentifiers

enum ShelfTargetImageFormat {
    case jpeg
    case png

    var utType: CFString {
        switch self {
        case .jpeg: return UTType.jpeg.identifier as CFString
        case .png: return UTType.png.identifier as CFString
        }
    }

    var ext: String {
        switch self {
        case .jpeg: return "jpg"
        case .png: return "png"
        }
    }

    var label: String {
        switch self {
        case .jpeg: return "JPG"
        case .png: return "PNG"
        }
    }
}

struct ShelfProcessOutcome {
    let createdURLs: [URL]
    let statusMessage: String
    let isError: Bool
}

enum ShelfFileProcessor {
    static let imageExtensions: Set<String> = [
        "png", "jpg", "jpeg", "webp", "heic", "heif", "tiff", "tif", "bmp", "gif"
    ]
    static let videoExtensions: Set<String> = ["mp4", "mov", "m4v"]
    static let officeExtensions: Set<String> = ["docx", "pptx"]
    static let compressibleExtensions: Set<String> =
        imageExtensions.union(videoExtensions).union(officeExtensions).union(["pdf"])

    static func isImage(_ url: URL) -> Bool {
        imageExtensions.contains(url.pathExtension.lowercased())
    }

    static func isCompressible(_ url: URL) -> Bool {
        compressibleExtensions.contains(url.pathExtension.lowercased())
    }

    private enum SingleCompressResult {
        case compressed(URL)
        case alreadyCompact
        case failed
    }

    // MARK: - Универсальное сжатие

    static func compress(urls: [URL]) async -> ShelfProcessOutcome {
        let targets = urls.filter { isCompressible($0) }
        guard !targets.isEmpty else {
            return ShelfProcessOutcome(createdURLs: [], statusMessage: "Нет файлов для сжатия", isError: true)
        }

        var created: [URL] = []
        var totalBefore: Int64 = 0
        var totalAfter: Int64 = 0
        var alreadyCompactCount = 0

        for url in targets {
            let scoped = url.startAccessingSecurityScopedResource()
            defer { if scoped { url.stopAccessingSecurityScopedResource() } }

            let beforeSize = fileSize(url)
            let ext = url.pathExtension.lowercased()

            let result: SingleCompressResult
            if imageExtensions.contains(ext) {
                result = await compressImage(url: url, originalSize: beforeSize)
            } else if ext == "pdf" {
                result = await compressPDF(url: url, originalSize: beforeSize)
            } else if officeExtensions.contains(ext) {
                result = await compressOfficeArchive(url: url, ext: ext, originalSize: beforeSize)
            } else if videoExtensions.contains(ext) {
                result = await compressVideo(url: url, originalSize: beforeSize)
            } else {
                result = .failed
            }

            switch result {
            case .compressed(let out):
                let afterSize = fileSize(out)
                if afterSize > 0 && (beforeSize == 0 || afterSize < beforeSize) {
                    created.append(out)
                    totalBefore += beforeSize
                    totalAfter += afterSize
                } else {
                    TemporaryFileStorageService.shared.removeTemporaryFileIfNeeded(at: out)
                    alreadyCompactCount += 1
                }
            case .alreadyCompact:
                alreadyCompactCount += 1
            case .failed:
                break
            }
        }

        if created.isEmpty {
            if alreadyCompactCount > 0 {
                return ShelfProcessOutcome(createdURLs: [], statusMessage: "Уже компактно (сжимать нечего)", isError: false)
            }
            return ShelfProcessOutcome(createdURLs: [], statusMessage: "Не удалось сжать файл", isError: true)
        }

        let beforeStr = formatBytes(totalBefore)
        let afterStr = formatBytes(totalAfter)
        let pct = totalBefore > 0 ? Int(round(Double(totalBefore - totalAfter) / Double(totalBefore) * 100)) : 0
        let msg = created.count == 1
            ? "Сжато: \(beforeStr) → \(afterStr) (-\(pct)%)"
            : "Сжато \(created.count) ф.: \(beforeStr) → \(afterStr) (-\(pct)%)"
        return ShelfProcessOutcome(createdURLs: created, statusMessage: msg, isError: false)
    }

    // MARK: - Конвертация картинок (HEIC/WEBP/PNG/JPG -> JPG/PNG)

    static func convertImages(urls: [URL], to format: ShelfTargetImageFormat) async -> ShelfProcessOutcome {
        let targets = urls.filter { isImage($0) }
        guard !targets.isEmpty else {
            return ShelfProcessOutcome(createdURLs: [], statusMessage: "Нет картинок для конвертации", isError: true)
        }

        var created: [URL] = []
        for url in targets {
            let scoped = url.startAccessingSecurityScopedResource()
            defer { if scoped { url.stopAccessingSecurityScopedResource() } }

            guard let cg = loadOrientedCGImage(from: url, maxDimension: nil) else { continue }
            let encoded: Data?
            switch format {
            case .jpeg:
                encoded = encodeJPEG(flattenToWhiteIfNeeded(cg), quality: 0.90)
            case .png:
                encoded = encodePNG(cg)
            }
            guard let data = encoded else { continue }
            let base = url.deletingPathExtension().lastPathComponent
            let name = "\(base).\(format.ext)"
            if let tempURL = await TemporaryFileStorageService.shared.createTempFile(for: .data(data, suggestedName: name)) {
                created.append(tempURL)
            }
        }

        if created.isEmpty {
            return ShelfProcessOutcome(createdURLs: [], statusMessage: "Не удалось конвертировать", isError: true)
        }
        let msg = created.count == 1
            ? "Готово: \(format.label)"
            : "Готово: \(created.count) → \(format.label)"
        return ShelfProcessOutcome(createdURLs: created, statusMessage: msg, isError: false)
    }

    // MARK: - Склейка картинок/сканов в один PDF (локально, без нейросети)

    static func mergeImagesToPDF(urls: [URL]) async -> ShelfProcessOutcome {
        let targets = urls.filter { isImage($0) }
        guard !targets.isEmpty else {
            return ShelfProcessOutcome(createdURLs: [], statusMessage: "Нет картинок для PDF", isError: true)
        }

        let pdfData = NSMutableData()
        guard let consumer = CGDataConsumer(data: pdfData as CFMutableData) else {
            return ShelfProcessOutcome(createdURLs: [], statusMessage: "Ошибка создания PDF", isError: true)
        }

        var pageCount = 0
        var pdfContext: CGContext?

        for url in targets {
            let scoped = url.startAccessingSecurityScopedResource()
            defer { if scoped { url.stopAccessingSecurityScopedResource() } }

            guard let cg = loadOrientedCGImage(from: url, maxDimension: 2200) else { continue }
            // Перекодируем страницу через JPEG, чтобы итоговый PDF был компактным.
            let pageCG: CGImage
            if let jpgData = encodeJPEG(flattenToWhiteIfNeeded(cg), quality: 0.84),
               let src = CGImageSourceCreateWithData(jpgData as CFData, nil),
               let decoded = CGImageSourceCreateImageAtIndex(src, 0, nil) {
                pageCG = decoded
            } else {
                pageCG = cg
            }

            // Масштабируем страницу в пункты (ширина ~595 pt как A4, сохраняя пропорции картинки).
            let w = CGFloat(pageCG.width)
            let h = CGFloat(pageCG.height)
            guard w > 0, h > 0 else { continue }
            let targetWidth: CGFloat = 595.0
            let scale = targetWidth / w
            var mediaBox = CGRect(x: 0, y: 0, width: targetWidth, height: h * scale)

            if pdfContext == nil {
                pdfContext = CGContext(consumer: consumer, mediaBox: &mediaBox, nil)
            }
            guard let ctx = pdfContext else { continue }

            ctx.beginPDFPage([kCGPDFContextMediaBox as String: NSValue(rect: mediaBox)] as CFDictionary)
            ctx.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
            ctx.fill(mediaBox)
            ctx.draw(pageCG, in: mediaBox)
            ctx.endPDFPage()
            pageCount += 1
        }

        pdfContext?.closePDF()

        guard pageCount > 0, pdfData.length > 0 else {
            return ShelfProcessOutcome(createdURLs: [], statusMessage: "Не удалось собрать PDF", isError: true)
        }

        let firstBase = targets.first?.deletingPathExtension().lastPathComponent ?? "document"
        let outName = pageCount == 1 ? "\(firstBase).pdf" : "\(firstBase)_merged_\(pageCount)p.pdf"
        guard let tempURL = await TemporaryFileStorageService.shared.createTempFile(
            for: .data(pdfData as Data, suggestedName: outName)
        ) else {
            return ShelfProcessOutcome(createdURLs: [], statusMessage: "Ошибка сохранения PDF", isError: true)
        }

        let sizeStr = formatBytes(Int64(pdfData.length))
        return ShelfProcessOutcome(
            createdURLs: [tempURL],
            statusMessage: "PDF готов: \(pageCount) стр. (\(sizeStr))",
            isError: false
        )
    }

    // MARK: - Реализация сжатия по форматам

    private static func compressImage(url: URL, originalSize: Int64) async -> SingleCompressResult {
        guard let cg = loadOrientedCGImage(from: url, maxDimension: 2048) else { return .failed }
        let base = url.deletingPathExtension().lastPathComponent
        let hasAlpha = imageHasMeaningfulAlpha(cg)

        if hasAlpha {
            if let png = encodePNG(cg), Int64(png.count) < originalSize {
                if let out = await TemporaryFileStorageService.shared.createTempFile(
                    for: .data(png, suggestedName: "\(base)_compressed.png")
                ) {
                    return .compressed(out)
                }
            }
            if originalSize > 1_500_000,
               let smaller = loadOrientedCGImage(from: url, maxDimension: 1440),
               let png = encodePNG(smaller),
               Int64(png.count) < originalSize,
               let out = await TemporaryFileStorageService.shared.createTempFile(
                   for: .data(png, suggestedName: "\(base)_compressed.png")
               ) {
                return .compressed(out)
            }
            return .alreadyCompact
        }

        let opaque = flattenToWhiteIfNeeded(cg)
        let qualities: [CGFloat] = [0.76, 0.62]
        for q in qualities {
            if let jpg = encodeJPEG(opaque, quality: q),
               originalSize == 0 || Int64(jpg.count) < Int64(Double(originalSize) * 0.92),
               let out = await TemporaryFileStorageService.shared.createTempFile(
                   for: .data(jpg, suggestedName: "\(base)_compressed.jpg")
               ) {
                return .compressed(out)
            }
        }
        return .alreadyCompact
    }

    private static func compressPDF(url: URL, originalSize: Int64) async -> SingleCompressResult {
        guard let doc = PDFDocument(url: url), doc.pageCount > 0 else { return .failed }
        let base = url.deletingPathExtension().lastPathComponent

        let presets: [(dpi: CGFloat, quality: CGFloat)] = [(144, 0.65), (108, 0.55)]
        for preset in presets {
            if let data = renderCompressedPDF(doc: doc, dpi: preset.dpi, jpegQuality: preset.quality),
               originalSize == 0 || Int64(data.count) < Int64(Double(originalSize) * 0.92),
               let out = await TemporaryFileStorageService.shared.createTempFile(
                   for: .data(data, suggestedName: "\(base)_compressed.pdf")
               ) {
                return .compressed(out)
            }
        }
        return .alreadyCompact
    }

    private static func renderCompressedPDF(doc: PDFDocument, dpi: CGFloat, jpegQuality: CGFloat) -> Data? {
        let outData = NSMutableData()
        guard let consumer = CGDataConsumer(data: outData as CFMutableData) else { return nil }
        var pdfContext: CGContext?
        let scale = dpi / 72.0

        for i in 0..<doc.pageCount {
            guard let page = doc.page(at: i) else { continue }
            let box = page.bounds(for: .mediaBox)
            guard box.width > 0, box.height > 0 else { continue }

            let pixelW = max(1, min(Int(box.width * scale), 2600))
            let pixelH = max(1, min(Int(box.height * scale), 3600))

            let colorSpace = CGColorSpaceCreateDeviceRGB()
            guard let bmp = CGContext(
                data: nil,
                width: pixelW,
                height: pixelH,
                bitsPerComponent: 8,
                bytesPerRow: 0,
                space: colorSpace,
                bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
            ) else { continue }

            bmp.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
            bmp.fill(CGRect(x: 0, y: 0, width: pixelW, height: pixelH))
            bmp.scaleBy(x: CGFloat(pixelW) / box.width, y: CGFloat(pixelH) / box.height)
            bmp.translateBy(x: -box.origin.x, y: -box.origin.y)
            page.draw(with: .mediaBox, to: bmp)

            guard let rendered = bmp.makeImage(),
                  let jpg = encodeJPEG(rendered, quality: jpegQuality),
                  let src = CGImageSourceCreateWithData(jpg as CFData, nil),
                  let jpgCG = CGImageSourceCreateImageAtIndex(src, 0, nil) else { continue }

            var pageRect = CGRect(origin: .zero, size: box.size)
            if pdfContext == nil {
                pdfContext = CGContext(consumer: consumer, mediaBox: &pageRect, nil)
            }
            guard let ctx = pdfContext else { continue }
            ctx.beginPDFPage([kCGPDFContextMediaBox as String: NSValue(rect: pageRect)] as CFDictionary)
            ctx.draw(jpgCG, in: pageRect)
            ctx.endPDFPage()
        }

        pdfContext?.closePDF()
        return outData.length > 0 ? (outData as Data) : nil
    }

    private static func compressOfficeArchive(url: URL, ext: String, originalSize: Int64) async -> SingleCompressResult {
        let fm = FileManager.default
        let workDir = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("office_compress_\(UUID().uuidString)", isDirectory: true)
        defer { try? fm.removeItem(at: workDir) }

        do {
            try fm.createDirectory(at: workDir, withIntermediateDirectories: true)
        } catch {
            return .failed
        }

        guard runTool("/usr/bin/unzip", args: ["-q", url.path, "-d", workDir.path], cwd: nil) else {
            return .failed
        }

        let mediaDirs = [
            workDir.appendingPathComponent("word/media", isDirectory: true),
            workDir.appendingPathComponent("ppt/media", isDirectory: true),
        ]

        for mediaDir in mediaDirs where fm.fileExists(atPath: mediaDir.path) {
            guard let files = try? fm.contentsOfDirectory(at: mediaDir, includingPropertiesForKeys: nil) else { continue }
            for imgURL in files {
                let imgExt = imgURL.pathExtension.lowercased()
                let origBytes = fileSize(imgURL)
                guard origBytes > 80_000 else { continue }

                if imgExt == "jpg" || imgExt == "jpeg" {
                    if let cg = loadOrientedCGImage(from: imgURL, maxDimension: 1600),
                       let jpg = encodeJPEG(flattenToWhiteIfNeeded(cg), quality: 0.70),
                       Int64(jpg.count) < origBytes {
                        try? jpg.write(to: imgURL, options: .atomic)
                    }
                } else if imgExt == "png" {
                    if let cg = loadOrientedCGImage(from: imgURL, maxDimension: 1600),
                       let png = encodePNG(cg),
                       Int64(png.count) < origBytes {
                        try? png.write(to: imgURL, options: .atomic)
                    }
                }
            }
        }

        let base = url.deletingPathExtension().lastPathComponent
        let outName = "\(base)_compressed.\(ext)"
        let outZip = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("office_out_\(UUID().uuidString)_\(outName)")
        defer { try? fm.removeItem(at: outZip) }

        guard runTool("/usr/bin/zip", args: ["-qr", "-9", outZip.path, "."], cwd: workDir),
              let data = try? Data(contentsOf: outZip) else {
            return .failed
        }

        guard originalSize == 0 || Int64(data.count) < Int64(Double(originalSize) * 0.96) else {
            return .alreadyCompact
        }

        if let out = await TemporaryFileStorageService.shared.createTempFile(
            for: .data(data, suggestedName: outName)
        ) {
            return .compressed(out)
        }
        return .failed
    }

    private static func compressVideo(url: URL, originalSize: Int64) async -> SingleCompressResult {
        let asset = AVURLAsset(url: url)
        let presets = [AVAssetExportPresetMediumQuality, AVAssetExportPreset1280x720]
        var chosenPreset: String?
        for preset in presets {
            if await AVAssetExportSession.compatibility(ofExportPreset: preset, with: asset, outputFileType: .mp4) {
                chosenPreset = preset
                break
            }
        }
        guard let preset = chosenPreset,
              let session = AVAssetExportSession(asset: asset, presetName: preset) else {
            return .failed
        }

        let base = url.deletingPathExtension().lastPathComponent
        let tempDir = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        do {
            try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        } catch {
            return .failed
        }
        let outURL = tempDir.appendingPathComponent("\(base)_compressed.mp4")
        session.shouldOptimizeForNetworkUse = true

        if #available(macOS 15.0, *) {
            do {
                try await session.export(to: outURL, as: .mp4)
            } catch {
                try? FileManager.default.removeItem(at: tempDir)
                return .failed
            }
        } else {
            session.outputURL = outURL
            session.outputFileType = .mp4
            let done: Bool = await withCheckedContinuation { continuation in
                nonisolated(unsafe) let boxSession = session
                boxSession.exportAsynchronously {
                    continuation.resume(returning: boxSession.status == .completed)
                }
            }
            if !done {
                try? FileManager.default.removeItem(at: tempDir)
                return .failed
            }
        }

        guard FileManager.default.fileExists(atPath: outURL.path) else {
            try? FileManager.default.removeItem(at: tempDir)
            return .failed
        }
        let afterSize = fileSize(outURL)
        if originalSize > 0 && afterSize >= originalSize {
            try? FileManager.default.removeItem(at: tempDir)
            return .alreadyCompact
        }
        return .compressed(outURL)
    }

    // MARK: - ImageIO / Process helpers

    private static func loadOrientedCGImage(from url: URL, maxDimension: Int?) -> CGImage? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
        if let maxDim = maxDimension {
            let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any]
            let w = props?[kCGImagePropertyPixelWidth] as? Int ?? 0
            let h = props?[kCGImagePropertyPixelHeight] as? Int ?? 0
            let targetMax = max(w, h) > maxDim ? maxDim : max(w, h, 1)
            let opts: [CFString: Any] = [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceShouldCacheImmediately: true,
                kCGImageSourceThumbnailMaxPixelSize: targetMax,
            ]
            return CGImageSourceCreateThumbnailAtIndex(source, 0, opts as CFDictionary)
        } else {
            let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any]
            let w = props?[kCGImagePropertyPixelWidth] as? Int ?? 0
            let h = props?[kCGImagePropertyPixelHeight] as? Int ?? 0
            if w > 0, h > 0 {
                let opts: [CFString: Any] = [
                    kCGImageSourceCreateThumbnailFromImageAlways: true,
                    kCGImageSourceCreateThumbnailWithTransform: true,
                    kCGImageSourceShouldCacheImmediately: true,
                    kCGImageSourceThumbnailMaxPixelSize: max(w, h),
                ]
                if let oriented = CGImageSourceCreateThumbnailAtIndex(source, 0, opts as CFDictionary) {
                    return oriented
                }
            }
            return CGImageSourceCreateImageAtIndex(source, 0, nil)
        }
    }

    private static func imageHasMeaningfulAlpha(_ cg: CGImage) -> Bool {
        switch cg.alphaInfo {
        case .none, .noneSkipFirst, .noneSkipLast:
            return false
        default:
            // Быстрая проверка на уменьшенной копии 32×32, есть ли реально прозрачные пиксели.
            let size = 32
            var pixels = [UInt8](repeating: 255, count: size * size * 4)
            guard let ctx = CGContext(
                data: &pixels,
                width: size,
                height: size,
                bitsPerComponent: 8,
                bytesPerRow: size * 4,
                space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            ) else { return false }
            ctx.draw(cg, in: CGRect(x: 0, y: 0, width: size, height: size))
            for i in stride(from: 3, to: pixels.count, by: 4) {
                if pixels[i] < 250 { return true }
            }
            return false
        }
    }

    private static func flattenToWhiteIfNeeded(_ cg: CGImage) -> CGImage {
        switch cg.alphaInfo {
        case .none, .noneSkipFirst, .noneSkipLast:
            return cg
        default:
            let w = cg.width
            let h = cg.height
            guard let ctx = CGContext(
                data: nil,
                width: w,
                height: h,
                bitsPerComponent: 8,
                bytesPerRow: 0,
                space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
            ) else { return cg }
            ctx.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
            ctx.fill(CGRect(x: 0, y: 0, width: w, height: h))
            ctx.draw(cg, in: CGRect(x: 0, y: 0, width: w, height: h))
            return ctx.makeImage() ?? cg
        }
    }

    private static func encodeJPEG(_ cg: CGImage, quality: CGFloat) -> Data? {
        let data = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(data as CFMutableData, UTType.jpeg.identifier as CFString, 1, nil) else {
            return nil
        }
        let opts: [CFString: Any] = [kCGImageDestinationLossyCompressionQuality: quality]
        CGImageDestinationAddImage(dest, cg, opts as CFDictionary)
        return CGImageDestinationFinalize(dest) ? (data as Data) : nil
    }

    private static func encodePNG(_ cg: CGImage) -> Data? {
        let data = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(data as CFMutableData, UTType.png.identifier as CFString, 1, nil) else {
            return nil
        }
        CGImageDestinationAddImage(dest, cg, nil)
        return CGImageDestinationFinalize(dest) ? (data as Data) : nil
    }

    private static func runTool(_ path: String, args: [String], cwd: URL?) -> Bool {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: path)
        p.arguments = args
        if let cwd { p.currentDirectoryURL = cwd }
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        do {
            try p.run()
            p.waitUntilExit()
            return p.terminationStatus == 0
        } catch {
            return false
        }
    }

    private static func fileSize(_ url: URL) -> Int64 {
        (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize).map(Int64.init) ?? 0
    }

    private static func formatBytes(_ bytes: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }
}

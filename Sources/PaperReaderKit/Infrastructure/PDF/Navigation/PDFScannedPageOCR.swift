import CoreGraphics
import CryptoKit
import Foundation
import PDFKit
import Vision
import os

/// On-device offline OCR engine for scanned PDF pages without a selectable text layer.
/// Invoked explicitly on opt-in OCR requests so raster-only pages retain deterministic fallback behavior by default.
public enum PDFScannedPageOCR {
    private enum ContentFingerprint: Hashable, Sendable {
        case file(path: String, size: Int, modifiedAt: Date)
        case pageDigest(Data)
    }

    private struct CacheKey: Hashable, Sendable {
        let fingerprint: ContentFingerprint
        let pageIndex: Int
        let bounds: [Double]
        let rotation: Int

        var diskFilename: String {
            var hasher = SHA256()
            hasher.update(data: Data("ocr-v1|\(pageIndex)|\(rotation)|".utf8))
            for component in bounds {
                hasher.update(data: Data("\(component.bitPattern):".utf8))
            }
            switch fingerprint {
            case .file(let path, let size, let modifiedAt):
                let meta = "file|\(path)|\(size)|\(modifiedAt.timeIntervalSinceReferenceDate.bitPattern)"
                hasher.update(data: Data(meta.utf8))
            case .pageDigest(let digest):
                hasher.update(data: Data("page|".utf8))
                hasher.update(data: digest)
            }
            return hasher.finalize().map { String(format: "%02x", $0) }.joined() + ".json"
        }
    }

    private struct CacheState: Sendable {
        static let capacity = 128
        var entries: [CacheKey: [PDFSourceSentence]] = [:]
        var order: [CacheKey] = []
        var diskCacheDirectory: URL?

        mutating func get(_ key: CacheKey) -> [PDFSourceSentence]? {
            guard let value = entries[key] else { return nil }
            if let index = order.firstIndex(of: key) {
                order.remove(at: index)
                order.append(key)
            }
            return value
        }

        mutating func set(_ value: [PDFSourceSentence], for key: CacheKey) {
            if entries[key] != nil {
                if let index = order.firstIndex(of: key) { order.remove(at: index) }
            } else if order.count >= Self.capacity {
                let evicted = order.removeFirst()
                entries.removeValue(forKey: evicted)
            }
            entries[key] = value
            order.append(key)
        }

        mutating func removeAll() {
            entries.removeAll()
            order.removeAll()
        }
    }

    private static let cache = OSAllocatedUnfairLock<CacheState>(initialState: CacheState())

    public static func configureDiskCache(directory: URL?) {
        cache.withLock { $0.diskCacheDirectory = directory }
    }

    static func clearCache() {
        cache.withLock { $0.removeAll() }
    }

    static var cachedPageCount: Int {
        cache.withLock { $0.entries.count }
    }

    public static func recognize(
        url: URL, pageIndex: Int, cacheDirectory: URL? = nil
    ) throws -> [PDFSourceSentence] {
        guard let document = PDFDocument(url: url), !document.isLocked,
            (0..<document.pageCount).contains(pageIndex),
            let page = document.page(at: pageIndex)
        else { throw ReaderError.message("无法读取原始 PDF 的这一页。") }
        defer { withExtendedLifetime(document) {} }
        return try recognize(on: page, pageIndex: pageIndex, cacheDirectory: cacheDirectory)
    }

    static func recognize(
        on page: PDFPage, pageIndex: Int, cacheDirectory: URL? = nil
    ) throws -> [PDFSourceSentence] {
        try Task.checkCancellation()
        let bounds = page.bounds(for: .cropBox)
        guard bounds.width > 16, bounds.height > 16 else { return [] }
        let cacheKey = makeCacheKey(for: page, pageIndex: pageIndex, bounds: bounds)
        if let cacheKey, let cached = cache.withLock({ $0.get(cacheKey) }) {
            return cached
        }
        let diskDirectory = cacheDirectory ?? cache.withLock { $0.diskCacheDirectory }
        if let cacheKey, let diskDirectory, let persisted = loadDiskCache(for: cacheKey, in: diskDirectory) {
            cache.withLock { $0.set(persisted, for: cacheKey) }
            return persisted
        }
        let scale: CGFloat = min(2.0, max(1.0, 1600 / max(bounds.width, bounds.height)))
        let pixelWidth = max(1, Int((bounds.width * scale).rounded()))
        let pixelHeight = max(1, Int((bounds.height * scale).rounded()))
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        guard
            let context = CGContext(
                data: nil, width: pixelWidth, height: pixelHeight, bitsPerComponent: 8, bytesPerRow: 0,
                space: colorSpace, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        else { return [] }
        context.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: pixelWidth, height: pixelHeight))
        context.scaleBy(x: scale, y: scale)
        context.translateBy(x: -bounds.minX, y: -bounds.minY)
        page.draw(with: .cropBox, to: context)
        guard let image = context.makeImage() else { return [] }

        try Task.checkCancellation()
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        request.usesLanguageCorrection = true
        request.recognitionLanguages = ["zh-Hans", "en-US"]
        let handler = VNImageRequestHandler(cgImage: image, options: [:])
        try handler.perform([request])
        try Task.checkCancellation()

        let observations = (request.results ?? []).compactMap {
            observation -> (text: String, rect: CGRect)? in
            guard let top = observation.topCandidates(1).first else { return nil }
            let text = top.string.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { return nil }
            let box = observation.boundingBox
            let pageRect = CGRect(
                x: bounds.minX + box.minX * bounds.width,
                y: bounds.minY + box.minY * bounds.height,
                width: box.width * bounds.width,
                height: box.height * bounds.height)
            return (text, pageRect)
        }
        let result: [PDFSourceSentence]
        if observations.isEmpty {
            result = []
        } else {
            // Sort top-to-bottom (higher Y first in PDF coordinates), then left-to-right.
            let ordered = observations.sorted { lhs, rhs in
                let dy = abs(lhs.rect.midY - rhs.rect.midY)
                if dy > max(lhs.rect.height, rhs.rect.height) * 0.45 {
                    return lhs.rect.midY > rhs.rect.midY
                }
                return lhs.rect.minX < rhs.rect.minX
            }
            result = ordered.enumerated().map { index, item in
                let r = item.rect
                return PDFSourceSentence(
                    id: "ocr-\(pageIndex)-\(index)",
                    text: item.text,
                    pageIndex: pageIndex,
                    rects: [[Double(r.minX), Double(r.minY), Double(r.width), Double(r.height)]],
                    paragraphID: "ocr-p-\(pageIndex)-\(index)")
            }
        }
        if let cacheKey {
            cache.withLock { $0.set(result, for: cacheKey) }
            if let diskDirectory { saveDiskCache(result, for: cacheKey, in: diskDirectory) }
        }
        return result
    }

    private static func loadDiskCache(for key: CacheKey, in directory: URL) -> [PDFSourceSentence]? {
        let fileURL = directory.appendingPathComponent(key.diskFilename)
        guard let data = try? Data(contentsOf: fileURL),
            let decoded = try? JSONDecoder().decode([PDFSourceSentence].self, from: data)
        else { return nil }
        return decoded
    }

    private static func saveDiskCache(_ sentences: [PDFSourceSentence], for key: CacheKey, in directory: URL) {
        guard let data = try? JSONEncoder().encode(sentences) else { return }
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try? data.write(to: directory.appendingPathComponent(key.diskFilename), options: .atomic)
    }

    private static func makeCacheKey(for page: PDFPage, pageIndex: Int, bounds: CGRect) -> CacheKey? {
        let fingerprint: ContentFingerprint
        if let url = page.document?.documentURL?.standardizedFileURL,
            let values = try? url.resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey]),
            let modifiedAt = values.contentModificationDate, let size = values.fileSize
        {
            fingerprint = .file(path: url.path, size: size, modifiedAt: modifiedAt)
        } else if let data = page.dataRepresentation {
            fingerprint = .pageDigest(Data(SHA256.hash(data: data)))
        } else {
            return nil
        }
        return CacheKey(
            fingerprint: fingerprint,
            pageIndex: pageIndex,
            bounds: [Double(bounds.minX), Double(bounds.minY), Double(bounds.width), Double(bounds.height)],
            rotation: page.rotation)
    }
}

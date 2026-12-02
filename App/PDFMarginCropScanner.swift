import CoreGraphics
import Foundation
import PDFKit
import ReaderCore

enum PDFMarginCropScanner {
    typealias Mode = ViewerSettings.PDF.MarginCropMode

    struct Source: Sendable {
        let url: URL
        let fileAccess: BookFileAccess.Lease?
        let geometry: PDFMarginCropMath.MeasurementSource<FileIdentity>
    }

    // The worker owns this PDFDocument until preparation is complete; the viewer owns it after that.
    final class PreparedCrop: @unchecked Sendable {
        let mode: Mode
        let document: PDFDocument?

        init(mode: Mode, document: PDFDocument?) {
            self.mode = mode
            self.document = document
        }
    }

    @MainActor
    static func prepare(_ source: Source, mode: Mode, pageCount: Int) async throws -> PreparedCrop {
        let worker = Task.detached(priority: .utility) {
            defer { withExtendedLifetime(source.fileAccess) {} }
            let (changes, signal) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
            let center = NotificationCenter.default
            _ = ProcessInfo.processInfo.thermalState
            let tokens = [ProcessInfo.thermalStateDidChangeNotification, .NSProcessInfoPowerStateDidChange].map {
                center.addObserver(forName: $0, object: nil, queue: nil) { _ in signal.yield(()) }
            }
            defer {
                tokens.forEach(center.removeObserver)
                signal.finish()
            }
            var powerChanges = changes.makeAsyncIterator()
            try await waitForPower(&powerChanges)
            guard let identity = try FileIdentity(of: source.url),
                  let measurements = source.geometry.measurements(for: identity, pageCount: pageCount),
                  let document = PDFDocument(url: source.url), !document.isLocked, document.pageCount == pageCount,
                  try FileIdentity(of: source.url) == identity else {
                throw PageReaderError.fileUnavailable
            }

            let pages: [PDFMarginCropMath.Page?]
            while true {
                try await waitForPower(&powerChanges)
                if let all = try measurements.advance(measuring: { index in
                    try Task.checkCancellation()
                    return autoreleasepool { document.page(at: index).flatMap(measure) }
                }) {
                    pages = all
                    break
                }
            }
            try await waitForPower(&powerChanges)
            let crops = PDFMarginCropMath.crops(for: mode, pages: pages)
            for (index, crop) in crops {
                try await waitForPower(&powerChanges)
                autoreleasepool { document.page(at: index)?.setBounds(crop.bounds, for: .cropBox) }
            }
            try Task.checkCancellation()
            guard try FileIdentity(of: source.url) == identity else { throw PageReaderError.fileUnavailable }
            return PreparedCrop(mode: mode, document: crops.isEmpty ? nil : document)
        }
        return try await withTaskCancellationHandler {
            try await worker.value
        } onCancel: {
            worker.cancel()
        }
    }

    private static func waitForPower(_ changes: inout AsyncStream<Void>.Iterator) async throws {
        try Task.checkCancellation()
        // Read the system state, not the policy snapshot: observer order is unspecified, so the
        // snapshot may not have refreshed yet when this wakes.
        while ReaderPowerPolicy.read().reduced {
            _ = await changes.next()
            try Task.checkCancellation()
        }
    }

    private static func measure(_ page: PDFPage) -> PDFMarginCropMath.Page? {
        let box = page.bounds(for: .cropBox)
        guard PDFMarginCropMath.isUsableBox(box), let pageRef = page.pageRef else { return nil }

        let longest = max(box.width, box.height)
        let width = max(1, Int((box.width / longest * 512).rounded()))
        let height = max(1, Int((box.height / longest * 512).rounded()))
        let scaleX = CGFloat(width) / box.width
        let scaleY = CGFloat(height) / box.height
        let offsetX = -box.minX * scaleX
        let offsetY = -box.minY * scaleY
        guard scaleX.isFinite, scaleY.isFinite, offsetX.isFinite, offsetY.isFinite else { return nil }

        let colorSpace = CGColorSpace(name: CGColorSpace.sRGB)!
        let bitmapInfo = CGBitmapInfo.byteOrder32Big.rawValue | CGImageAlphaInfo.noneSkipLast.rawValue
        guard let context = CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
            space: colorSpace, bitmapInfo: bitmapInfo
        ), let data = context.data else { return nil }
        context.setFillColor(gray: 1, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: CGFloat(width), height: CGFloat(height)))
        context.concatenate(CGAffineTransform(a: scaleX, b: 0, c: 0, d: scaleY, tx: offsetX, ty: offsetY))
        context.drawPDFPage(pageRef)
        let ink = withExtendedLifetime(context) {
            PDFMarginCropMath.inkBounds(
                inRGBX: UnsafeBufferPointer(start: data.assumingMemoryBound(to: UInt8.self), count: width * height * 4),
                width: width, height: height
            )
        }

        // Link and annotation hit areas, plus searchable text (including OCR), can extend past their visible ink.
        var protected = page.annotations.reduce(CGRect.null) { $0.union($1.bounds) }
        let characters = page.numberOfCharacters
        if characters > 0 {
            guard let selection = page.selection(for: NSRange(location: 0, length: characters)) else { return nil }
            protected = protected.union(selection.bounds(for: page))
        }
        return PDFMarginCropMath.Page(box: box, rotation: page.rotation, rasterInk: ink, protectedBounds: protected)
    }
}

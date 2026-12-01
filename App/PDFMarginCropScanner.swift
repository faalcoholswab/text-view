import Foundation
import os
import PDFKit
import ReaderCore

enum PDFMarginCropScanner {
    typealias Mode = ViewerSettings.PDF.MarginCropMode

    struct Source: Sendable {
        let url: URL
        let fileAccess: BookFileAccess.Lease?
        private let cache = OSAllocatedUnfairLock<(FileIdentity, PDFMarginCropMath.Measurements)?>(initialState: nil)

        init(url: URL, fileAccess: BookFileAccess.Lease?) {
            self.url = url
            self.fileAccess = fileAccess
        }

        func measurements(for identity: FileIdentity?, count: Int) -> PDFMarginCropMath.Measurements {
            guard let identity else { return .init(pageCount: count) }
            return cache.withLock { cached in
                if let (previous, measurements) = cached, previous == identity, measurements.pageCount == count {
                    return measurements
                }
                let measurements = PDFMarginCropMath.Measurements(pageCount: count)
                cached = (identity, measurements)
                return measurements
            }
        }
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
            let tokens = [ProcessInfo.thermalStateDidChangeNotification, .NSProcessInfoPowerStateDidChange].map {
                center.addObserver(forName: $0, object: nil, queue: nil) { _ in signal.yield(()) }
            }
            defer {
                tokens.forEach(center.removeObserver)
                signal.finish()
            }
            var powerChanges = changes.makeAsyncIterator()
            try await waitForPower(&powerChanges)
            let identity = try FileIdentity(of: source.url)
            guard let document = PDFDocument(url: source.url), !document.isLocked, document.pageCount == pageCount else {
                return PreparedCrop(mode: mode, document: nil)
            }

            let measurements = source.measurements(for: identity, count: pageCount)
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
        let longest = max(box.width, box.height)
        guard !box.isEmpty, !box.isInfinite, longest.isFinite, let pageRef = page.pageRef else { return nil }

        let width = max(1, Int((box.width / longest * 512).rounded()))
        let height = max(1, Int((box.height / longest * 512).rounded()))
        let colorSpace = CGColorSpace(name: CGColorSpace.sRGB)!
        let bitmapInfo = CGBitmapInfo.byteOrder32Big.rawValue | CGImageAlphaInfo.noneSkipLast.rawValue
        guard let context = CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
            space: colorSpace, bitmapInfo: bitmapInfo
        ), let data = context.data else { return nil }
        context.setFillColor(gray: 1, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: CGFloat(width), height: CGFloat(height)))
        context.scaleBy(x: CGFloat(width) / box.width, y: CGFloat(height) / box.height)
        context.translateBy(x: -box.minX, y: -box.minY)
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

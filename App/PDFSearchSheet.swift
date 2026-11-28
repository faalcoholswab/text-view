import Foundation
import os
import PDFKit
import SwiftUI
import TextEngine
import UIKit

struct PDFSearchLocation: Sendable {
    let pageIndex: Int
    let range: NSRange
}

@MainActor
struct PDFSearchSheet: View {
    let controller: ReaderSearchController<PDFSearchLocation>
    let fileURL: URL
    let pick: (PDFSearchLocation) -> Void

    var body: some View {
        let url = fileURL
        let search = PDFTextSearch.shared
        ReaderSearchSheet(controller: controller, limit: PDFTextSearch.limit) { query in
            try await search.search(fileURL: url, query: query)
        } pick: { pick($0) }
    }
}

actor PDFTextSearch {
    @MainActor static let shared: PDFTextSearch = {
        _ = ReaderPowerPolicy.shared
        let search = PDFTextSearch()
        // The observer shares the singleton's process lifetime.
        _ = NotificationCenter.default.addObserver(
            forName: UIApplication.didReceiveMemoryWarningNotification, object: nil, queue: nil
        ) { [weak search] _ in
            search?.receiveMemoryWarning()
        }
        return search
    }()
    static let limit = TextSearchEngine.defaultMaxResults
    private static let pageBatchSize = 120
    private static let cacheByteLimit = 16 * 1_024 * 1_024

    private struct DocumentVersion: Equatable {
        let url: URL
        let inode: NSNumber?
        let modified: Date?
        let size: NSNumber?

        init(url: URL) throws {
            let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
            self.url = url
            inode = attributes[.systemFileNumber] as? NSNumber
            modified = attributes[.modificationDate] as? Date
            size = attributes[.size] as? NSNumber
        }
    }

    private var documentVersion: DocumentVersion?
    private var cacheGeneration = 0
    private var cachedPageCount: Int?
    private var pageText: [Int: String] = [:]
    private var cachedBytes = 0
    private let memoryWarnings = OSAllocatedUnfairLock(initialState: UInt64(0))
    private var handledWarning: UInt64 = 0

    private nonisolated func receiveMemoryWarning() {
        memoryWarnings.withLock { $0 &+= 1 }
        Task { await self.purgeAfterMemoryWarning() }
    }

    @discardableResult
    private func purgeAfterMemoryWarning() -> UInt64 {
        let warning = memoryWarnings.withLock { $0 }
        if warning != handledWarning {
            clearPageCache()
            handledWarning = warning
        }
        return warning
    }

    private func clearPageCache() {
        pageText.removeAll()
        cachedBytes = 0
        cachedPageCount = nil
    }

    func invalidate(fileURL: URL) {
        guard documentVersion?.url == fileURL else { return }
        clearPageCache()
        documentVersion = nil
        cacheGeneration &+= 1
    }

    private func cache(_ text: String, for page: Int) {
        // Account for bridged PDFKit strings (which may use UTF-16) and empty-page entries.
        let cost = max(text.utf8.count, text.utf16.count * 2) + 128
        guard cost <= Self.cacheByteLimit - cachedBytes else { return }
        pageText[page] = text
        cachedBytes += cost
    }

    // PDFKit cannot interrupt an extraction mid-page. Keep its document on this actor
    // (not the view's PDFDocument) and check cancellation and power between pages.
    func search(fileURL: URL, query: String) async throws -> ReaderSearchResults<PDFSearchLocation> {
        try Task.checkCancellation()
        let searchWarning = purgeAfterMemoryWarning()
        let version = try DocumentVersion(url: fileURL)
        if documentVersion != version {
            clearPageCache()
            documentVersion = version
            cacheGeneration &+= 1
        }
        let generation = cacheGeneration
        let matcher = try PDFSearchMatcher(query: query)
        var hits: [ReaderSearchHit<PDFSearchLocation>] = []
        var pdf: PDFDocument?
        func open() throws -> PDFDocument {
            if let pdf { return pdf }
            guard let document = PDFDocument(url: fileURL), !document.isLocked else {
                throw CocoaError(.fileReadCorruptFile)
            }
            pdf = document
            return document
        }

        try await Self.waitForPower()
        let totalPages = try autoreleasepool {
            try (generation == cacheGeneration ? cachedPageCount : nil) ?? open().pageCount
        }
        if generation == cacheGeneration, purgeAfterMemoryWarning() == searchWarning { cachedPageCount = totalPages }
        for pageIndex in 0..<totalPages {
            // Bound the lifetime of PDFKit's own page caches. Fully cached batches never open the file.
            if pageIndex > 0, pageIndex.isMultiple(of: Self.pageBatchSize) { pdf = nil }
            try await Self.waitForPower()
            let truncated = try autoreleasepool {
                purgeAfterMemoryWarning()
                let text: String
                if generation == cacheGeneration, let cached = pageText[pageIndex] {
                    text = cached
                } else {
                    text = try open().page(at: pageIndex)?.string ?? ""
                    if generation == cacheGeneration, purgeAfterMemoryWarning() == searchWarning {
                        cache(text, for: pageIndex)
                    }
                }
                let matches = try matcher.matches(in: text, maxResults: Self.limit - hits.count)
                let source = text as NSString
                for range in matches.ranges {
                    hits.append(ReaderSearchHit(
                        id: hits.count, location: PDFSearchLocation(pageIndex: pageIndex, range: range),
                        label: String(localized: "\(pageIndex + 1)쪽"), snippet: Self.snippet(in: source, around: range)
                    ))
                }
                return matches.isTruncated
            }
            if truncated { return ReaderSearchResults(hits: hits, isTruncated: true) }
        }
        return ReaderSearchResults(hits: hits, isTruncated: false)
    }

    private static func waitForPower() async throws {
        if ReaderPowerPolicy.current.reduced { try await Task.sleep(for: .milliseconds(40)) }
        while ReaderPowerPolicy.current.critical { try await Task.sleep(for: .milliseconds(400)) }
        try Task.checkCancellation()
    }

    private static func snippet(in text: NSString, around match: NSRange) -> String {
        let start = max(0, match.location - 48)
        let after = min(text.length, NSMaxRange(match) + 68)
        let end = min(start + 160, after)
        let bounds = text.rangeOfComposedCharacterSequences(for: NSRange(location: start, length: end - start))
        let context = text.substring(with: bounds).split(whereSeparator: \.isWhitespace).joined(separator: " ")
        return (bounds.location == 0 ? "" : "…") + context + (NSMaxRange(bounds) == text.length ? "" : "…")
    }
}

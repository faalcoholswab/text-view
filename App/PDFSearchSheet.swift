import DesignSystem
import Foundation
import os
import PDFKit
import SwiftUI
import TextEngine
import UIKit

struct PDFSearchLocation: Equatable, Sendable {
    let pageIndex: Int
    let range: NSRange
}

@MainActor
struct PDFSearchSheet: View {
    let controller: ReaderSearchController<PDFSearchLocation>
    let fileURL: URL
    let pick: (PDFSearchLocation) -> Void
    var recordsHistory = true
    @ObservedObject private var history = ReaderSearchHistoryStore.shared
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @FocusState private var fieldFocused: Bool

    var body: some View {
        VStack(spacing: 0) {
            VStack(alignment: .leading, spacing: ReadingSpacing.tight) {
                TextField("검색어", text: Binding(get: { controller.query }, set: updateQuery))
                    .textFieldStyle(.roundedBorder)
                    .submitLabel(.search)
                    .autocorrectionDisabled()
                    .textInputAutocapitalization(.never)
                    .focused($fieldFocused)
                    .onSubmit { submit(controller.query) }
                    .frame(minHeight: ReadingSpacing.minTouchTarget)
                    .accessibilityLabel("본문 검색어")
                    .accessibilityHint("찾을 낱말을 입력하면 자동으로 검색해요.")
                if recordsHistory {
                    ReaderSearchHistoryChips(
                        entries: history.entries, onSelect: submit, onRemove: history.remove, onClear: history.clear
                    )
                }
            }
            .padding(.horizontal, ReadingSpacing.item)
            .padding(.vertical, ReadingSpacing.tight)
            Divider()
            results
        }
        .navigationTitle("본문 검색")
        .navigationBarTitleDisplayMode(.inline)
        .task {
            guard controller.query.isEmpty else { return }
            await Task.yield()
            if !Task.isCancelled { fieldFocused = true }
        }
    }

    private func updateQuery(_ query: String) {
        let url = fileURL
        let search = PDFTextSearch.shared
        controller.update(query) { try await search.search(fileURL: url, query: $0) }
    }

    private func submit(_ query: String) {
        recordHistory(query)
        updateQuery(query)
        fieldFocused = false
    }

    private func recordHistory(_ query: String) {
        if recordsHistory { history.record(query) }
    }

    @ViewBuilder
    private var results: some View {
        switch controller.state {
        case .idle:
            ContentUnavailableView(
                "검색어를 입력해 주세요", systemImage: "magnifyingglass",
                description: Text("본문에서 찾을 낱말을 입력하면 결과가 표시돼요.")
            )
        case .searching:
            ProgressView("검색하는 중…")
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .accessibilityLabel("본문을 검색하는 중이에요")
        case .results(let results):
            if results.hits.isEmpty {
                ContentUnavailableView(
                    "검색 결과가 없어요", systemImage: "magnifyingglass",
                    description: Text("다른 검색어로 다시 찾아보세요.")
                )
            } else {
                if results.isTruncated {
                    Text("검색 결과가 많아 처음 \(PDFTextSearch.limit)개만 표시해요.")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(ReadingSpacing.item)
                }
                List(results.hits) { hit in
                    Button {
                        recordHistory(controller.query)
                        pick(hit.location)
                    } label: {
                        VStack(alignment: .leading, spacing: ReadingSpacing.tight) {
                            Text(verbatim: hit.label)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            Text(verbatim: hit.snippet)
                                .foregroundStyle(.primary)
                                .multilineTextAlignment(.leading)
                                .lineLimit(dynamicTypeSize.isAccessibilitySize ? nil : 3)
                        }
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, minHeight: ReadingSpacing.minTouchTarget, alignment: .leading)
                        .contentShape(Rectangle())
                    }
                    .accessibilityElement(children: .combine)
                    .accessibilityHint("눌러서 해당 위치로 이동해요.")
                }
                .listStyle(.plain)
                .scrollDismissesKeyboard(.interactively)
            }
        case .failed:
            ContentUnavailableView(
                "본문을 검색하지 못했어요", systemImage: "exclamationmark.magnifyingglass",
                description: Text("잠시 뒤 다시 시도해 주세요.")
            )
        }
    }
}

actor PDFTextSearch {
    @MainActor static let shared: PDFTextSearch = {
        _ = ReaderPowerPolicy.shared
        let search = PDFTextSearch()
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
        let cost = max(text.utf8.count, text.utf16.count * 2) + 128
        guard cost <= Self.cacheByteLimit - cachedBytes else { return }
        pageText[page] = text
        cachedBytes += cost
    }

    // PDFKit cannot interrupt mid-page; check cancellation and power between pages.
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

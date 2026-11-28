import CryptoKit
import Foundation
import PDFKit
import ReaderCore
import UIKit

@MainActor
enum PDFReaderAnchor {
    /// Versioned data in the existing PDF snippet field; untagged legacy snippets still resolve.
    private static let quoteAnchorTag = "\u{0}text-view.pdf-quote.v1:"

    static func capture(_ selection: PDFSelection, in document: PDFDocument) -> ReaderAnnotationSelection? {
        guard selection.pages.count == 1, let page = selection.pages.first,
              let string = page.string else { return nil }
        let text = string as NSString
        let index = document.index(for: page)
        guard (0..<document.pageCount).contains(index) else { return nil }
        let ranges = (0..<selection.numberOfTextRanges(on: page)).map { selection.range(at: $0, on: page) }
            .sorted { $0.location < $1.location }
        guard let first = ranges.first else { return nil }
        var end = first.location
        for part in ranges {
            guard part.location != NSNotFound, part.location <= text.length,
                  part.length > 0, part.length <= text.length - part.location else { return nil }
            if part.location > end {
                let gap = text.substring(with: NSRange(location: end, length: part.location - end))
                guard gap.allSatisfy(\.isWhitespace) else { return nil }
            }
            end = max(end, NSMaxRange(part))
        }
        let range = NSRange(location: first.location, length: end - first.location)
        let quote = text.substring(with: range)
        guard !quote.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        let snippet = snippet(in: text, at: range, quote: quote, pageString: string)
        return ReaderAnnotationSelection(anchor: .pdfPage(pageIndex: index, snippet: snippet), text: quote)
    }

    static func range(for anchor: AnnotationAnchor, quote: String, on page: PDFPage) -> NSRange? {
        guard case let .pdfPage(_, snippet) = anchor, !quote.isEmpty, !snippet.isEmpty,
              let string = page.string else { return nil }
        let text = string as NSString
        if snippet.hasPrefix(quoteAnchorTag) {
            let data = Data(snippet.dropFirst(quoteAnchorTag.count).utf8)
            guard let saved = try? JSONDecoder().decode(PDFQuoteAnchor.self, from: data) else { return nil }
            return saved.range(of: quote, in: string, pageDigest: digest(string))
        }
        guard let match = uniqueRange(of: snippet, in: text) else { return nil }
        let snippetText = snippet as NSString
        let length = (quote as NSString).length
        if snippetText.range(of: quote, options: [.literal, .anchored]).location == 0 {
            return NSRange(location: match.location, length: length)
        }
        if snippetText.range(of: quote, options: [.literal, .anchored, .backwards]).location != NSNotFound {
            return NSRange(location: NSMaxRange(match) - length, length: length)
        }
        return nil
    }

    private static func snippet(in text: NSString, at range: NSRange, quote: String, pageString: String) -> String {
        if uniqueRange(of: quote, in: text) != nil { return quote }
        guard let saved = PDFQuoteAnchor(quote: quote, range: range, pageText: pageString, pageDigest: digest(pageString)),
              let data = try? JSONEncoder().encode(saved) else { return quote }
        return quoteAnchorTag + String(decoding: data, as: UTF8.self)
    }

    private static func digest(_ text: String) -> String {
        Data(SHA256.hash(data: Data(text.utf8))).base64EncodedString()
    }

    private static func uniqueRange(of snippet: String, in text: NSString) -> NSRange? {
        let first = text.range(of: snippet, options: .literal)
        guard first.location != NSNotFound else { return nil }
        let next = NSRange(location: first.location + 1, length: text.length - first.location - 1)
        return text.range(of: snippet, options: .literal, range: next).location == NSNotFound ? first : nil
    }
}

/// Owns only this reader's transient markup. Never serializes or saves a `PDFDocument`.
@MainActor
final class PDFReaderAnnotationOverlay {
    private struct PageMarkup {
        let page: PDFPage
        let values: [BookAnnotation]
        let highlights: [(UUID, PDFAnnotation)]
    }

    private var byPage: [Int: [BookAnnotation]] = [:]
    private var rendered: [Int: PageMarkup] = [:]
    private var values: [BookAnnotation] = []

    func update(_ annotations: [BookAnnotation]) -> Bool {
        guard values != annotations else { return false }
        values = annotations
        byPage.removeAll(keepingCapacity: true)
        for annotation in annotations {
            if case let .pdfPage(index, _) = annotation.anchor { byPage[index, default: []].append(annotation) }
        }
        return true
    }

    func sync(in view: PDFView) {
        guard let document = view.document else { return }
        let visible = byPage.isEmpty ? [] : view.visiblePages
        let visibleIndexes = Set(visible.map { document.index(for: $0) })
        for index in Array(rendered.keys) where !visibleIndexes.contains(index) { erase(index, in: view) }
        for page in visible {
            let index = document.index(for: page)
            guard let entries = byPage[index], !entries.isEmpty else {
                erase(index, in: view)
                continue
            }
            if let current = rendered[index], current.page == page, current.values == entries { continue }
            erase(index, in: view)
            var highlights: [(UUID, PDFAnnotation)] = []
            for entry in entries {
                guard let range = PDFReaderAnchor.range(for: entry.anchor, quote: entry.selectedText, on: page),
                      let selection = page.selection(for: range) else { continue }
                for line in selection.selectionsByLine() {
                    let bounds = line.bounds(for: page)
                    guard !bounds.isEmpty, !bounds.isInfinite else { continue }
                    let mark = PDFAnnotation(bounds: bounds, forType: .highlight, withProperties: nil)
                    mark.color = entry.color.annotationColor.withAlphaComponent(0.34)
                    mark.shouldPrint = false
                    page.addAnnotation(mark)
                    highlights.append((entry.id, mark))
                }
            }
            rendered[index] = PageMarkup(page: page, values: entries, highlights: highlights)
            if !highlights.isEmpty { view.annotationsChanged(on: page) }
        }
    }

    func id(at point: CGPoint, in view: PDFView) -> UUID? {
        guard let document = view.document, let page = view.page(for: point, nearest: false),
              let markup = rendered[document.index(for: page)] else { return nil }
        let location = view.convert(point, to: page)
        return markup.highlights.reversed().first { $0.1.bounds.contains(location) }?.0
    }

    func removeAll(from view: PDFView) {
        for index in Array(rendered.keys) { erase(index, in: view) }
    }

    private func erase(_ index: Int, in view: PDFView) {
        guard let old = rendered.removeValue(forKey: index), !old.highlights.isEmpty else { return }
        for (_, mark) in old.highlights { old.page.removeAnnotation(mark) }
        view.annotationsChanged(on: old.page)
    }
}

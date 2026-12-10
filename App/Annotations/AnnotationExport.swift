import Foundation
import ReaderCore
import SwiftUI
import UniformTypeIdentifiers
import UIKit

struct AnnotationExport: Identifiable, Sendable {
    let directory: URL
    let files: [URL]
    let format: Format
    let bookIDs: Set<UUID>
    var id: URL { directory }

    private static let directoryPrefix = "annotations-"

    enum Format: CaseIterable, Identifiable, Sendable {
        case markdown, obsidian, plainText, readwise, json
        var id: Self { self }
        var label: String {
            switch self {
            case .markdown: "Markdown (.md)"
            case .obsidian: "Obsidian (.md)"
            case .plainText: String(localized: "텍스트 (.txt)")
            case .readwise: "Readwise (.csv)"
            case .json: "JSON (.json)"
            }
        }
        var fileExtension: String {
            switch self {
            case .markdown, .obsidian: "md"
            case .plainText: "txt"
            case .readwise: "csv"
            case .json: "json"
            }
        }
        var type: UTType {
            switch self {
            case .markdown, .obsidian: UTType(importedAs: "net.daringfireball.markdown", conformingTo: .plainText)
            case .plainText: .plainText
            case .readwise: .commaSeparatedText
            case .json: .json
            }
        }
    }

    static func create(
        _ format: Format, books: [Book], entries: [BookAnnotation], scope: LibraryOrganizer.Scope
    ) throws -> Self {
        let allowed = books.filter(scope.includes)
        let allowedIDs = Set(allowed.map(\.id))
        let entries = entries.filter { allowedIDs.contains($0.bookID) }
        guard !entries.isEmpty else { throw CocoaError(.fileWriteUnknown) }
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent(directoryPrefix + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        do {
            func write(_ data: Data, name: String) throws -> URL {
                let url = directory.appendingPathComponent(name).appendingPathExtension(format.fileExtension)
                try data.write(to: url, options: [.atomic, .completeFileProtection])
                return url
            }

            let files: [URL]
            switch format {
            case .markdown, .obsidian:
                let byBook = Dictionary(grouping: entries, by: \.bookID)
                let exporting = allowed.filter { byBook[$0.id] != nil }
                files = try exporting.enumerated().compactMap { index, book in
                    guard let text = AnnotationExporter.markdown(
                        for: book, annotations: byBook[book.id] ?? [],
                        variant: format == .obsidian ? .obsidian : .markdown, scope: scope
                    ) else { return nil }
                    let title = safeTitle(book.title)
                    let name = exporting.count == 1 ? title : "\(index + 1) - \(title)"
                    return try write(Data(text.utf8), name: name)
                }
            case .plainText:
                let text = AnnotationExporter.plainText(entries, books: allowed, scope: scope)
                files = [try write(Data(text.utf8), name: "annotations")]
            case .readwise:
                let csv = AnnotationExporter.readwiseCSV(entries, books: allowed, scope: scope)
                files = [try write(Data(csv.utf8), name: "readwise")]
            case .json:
                files = [try write(AnnotationExporter.json(entries), name: "annotations")]
            }
            return Self(directory: directory, files: files, format: format, bookIDs: Set(entries.map(\.bookID)))
        } catch {
            try? FileManager.default.removeItem(at: directory)
            throw error
        }
    }

    func removeFiles() {
        try? FileManager.default.removeItem(at: directory)
    }

    static func removeLeftovers(createdBefore processStart: Date) {
        FileManager.default.removeTemporaryItems(createdBefore: processStart) {
            $0.lastPathComponent.hasPrefix(directoryPrefix)
        }
    }

    private static func safeTitle(_ title: String) -> String {
        let separators = CharacterSet(charactersIn: "/\\:").union(.controlCharacters)
        let name = title.components(separatedBy: separators).joined(separator: "-")
            .trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: ".")))
        guard !name.isEmpty else { return "annotations" }
        var bounded = ""
        for scalar in name.unicodeScalars.prefix(48) { bounded.unicodeScalars.append(scalar) }
        return bounded
    }
}

@MainActor
struct AnnotationShareSheet: UIViewControllerRepresentable {
    let export: AnnotationExport
    let finish: @MainActor () -> Void

    func makeUIViewController(context: Context) -> UIActivityViewController {
        let items = export.files.map { ExportShareItem(url: $0, type: export.format.type.identifier) }
        let controller = UIActivityViewController(activityItems: items, applicationActivities: nil)
        let finish = self.finish
        controller.completionWithItemsHandler = { _, _, _, _ in
            Task { @MainActor in finish() }
        }
        return controller
    }

    func updateUIViewController(_ controller: UIActivityViewController, context: Context) {}
}

private final class ExportShareItem: NSObject, UIActivityItemSource {
    let url: URL
    let type: String

    init(url: URL, type: String) {
        self.url = url
        self.type = type
    }

    func activityViewControllerPlaceholderItem(_ activityViewController: UIActivityViewController) -> Any { url }

    func activityViewController(
        _ activityViewController: UIActivityViewController, itemForActivityType activityType: UIActivity.ActivityType?
    ) -> Any? { url }

    func activityViewController(
        _ activityViewController: UIActivityViewController,
        dataTypeIdentifierForActivityType activityType: UIActivity.ActivityType?
    ) -> String { type }
}

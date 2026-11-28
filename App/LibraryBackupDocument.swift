import Foundation
import ReaderCore
import SwiftUI
import UIKit
import UniformTypeIdentifiers

extension UTType {
    static let textViewBackup = UTType(exportedAs: "com.local.textview.backup", conformingTo: .archive)
}

/// Exporting a URL lets Files copy the archive without constructing a FileWrapper from its bytes.
@MainActor
struct BackupFilesExporter: UIViewControllerRepresentable {
    let url: URL
    let onFinish: (Bool) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(onFinish: onFinish) }

    func makeUIViewController(context: Context) -> UIDocumentPickerViewController {
        let picker = UIDocumentPickerViewController(forExporting: [url], asCopy: true)
        picker.delegate = context.coordinator
        picker.shouldShowFileExtensions = true
        return picker
    }

    func updateUIViewController(_ controller: UIDocumentPickerViewController, context: Context) {}

    @MainActor
    final class Coordinator: NSObject, UIDocumentPickerDelegate {
        let onFinish: (Bool) -> Void

        init(onFinish: @escaping (Bool) -> Void) { self.onFinish = onFinish }

        func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
            onFinish(!urls.isEmpty)
        }

        func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) {
            onFinish(false)
        }
    }
}

struct LibraryBackupDocument: FileDocument {
    static let readableContentTypes: [UTType] = [.json]
    private static let maximumSize = 32 * 1024 * 1024
    let data: Data

    private enum ReadError: LocalizedError {
        case tooLarge
        var errorDescription: String? { String(localized: "백업 파일이 32MB를 넘어 불러올 수 없어요.") }
    }

    init(data: Data) throws {
        guard data.count <= Self.maximumSize else { throw ReadError.tooLarge }
        self.data = data
    }

    init(configuration: ReadConfiguration) throws {
        guard let data = configuration.file.regularFileContents else { throw CocoaError(.fileReadCorruptFile) }
        try self.init(data: data)
    }

    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
        FileWrapper(regularFileWithContents: data)
    }

    static func read(_ url: URL) throws -> LibraryBackupSnapshot {
        let data = try CoordinatedFileRead.read(url) { input, _ in
            let values = try input.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
            guard values.isRegularFile == true, values.isSymbolicLink != true,
                  let size = values.fileSize else { throw CocoaError(.fileReadCorruptFile) }
            guard size <= maximumSize else { throw ReadError.tooLarge }
            let file = try FileHandle(forReadingFrom: input)
            defer { try? file.close() }
            let bytes = try file.read(upToCount: maximumSize + 1) ?? Data()
            guard bytes.count <= maximumSize else { throw ReadError.tooLarge }
            return bytes
        }
        return try LibraryBackupSnapshot.decode(fromJSON: data)
    }
}

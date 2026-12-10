import Darwin
import Foundation
import ReaderCore
import UniformTypeIdentifiers

struct ShareInboxWriter: Sendable {
    let container: URL

    enum Failure: Error {
        case fileTooLarge, unsupported, inboxFull, busy, storage

        var message: String {
            switch self {
            case .fileTooLarge: return String(localized: "파일은 128MB까지 보낼 수 있어요.")
            case .unsupported: return String(localized: "지원하는 책 파일이나 http 또는 https 링크를 선택해 주세요.")
            case .inboxFull: return String(localized: "받은 항목이 가득 찼어요. Text View를 열어 먼저 가져와 주세요.")
            case .busy: return String(localized: "공유 저장소를 사용 중이에요. 잠시 뒤 다시 공유해 주세요.")
            case .storage: return String(localized: "공유 항목을 저장하지 못했어요. 저장 공간을 확인한 뒤 다시 시도해 주세요.")
            }
        }
    }

    @MainActor
    func stage(_ provider: NSItemProvider) async throws {
        let suggested = provider.suggestedName
        if provider.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) {
            try await stageURL(from: provider, type: .fileURL, suggested: suggested)
        } else if provider.hasItemConformingToTypeIdentifier(UTType.url.identifier) {
            try await stageURL(from: provider, type: .url, suggested: suggested)
        } else {
            let types = provider.registeredTypeIdentifiers.compactMap { UTType($0) }
            let type = types.first { $0.preferredFilenameExtension.flatMap(BookFormat.init(fileExtension:)) != nil }
                ?? types.first { $0.conforms(to: .data) }
            guard let type else { throw Failure.unsupported }
            let suffix = type.preferredFilenameExtension
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                provider.loadFileRepresentation(forTypeIdentifier: type.identifier) { file, error in
                    continuation.resume(with: Result {
                        if let error { throw error }
                        guard let file else { throw Failure.unsupported }
                        // The provider deletes the temporary file when this callback returns.
                        try stageFile(file, suggested: suggested, preferredSuffix: suffix)
                    })
                }
            }
        }
    }

    @MainActor
    private func stageURL(from provider: NSItemProvider, type: UTType, suggested: String?) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            provider.loadItem(forTypeIdentifier: type.identifier, options: nil) { item, error in
                continuation.resume(with: Result {
                    if let error { throw error }
                    guard let url = item as? URL else { throw Failure.unsupported }
                    if url.isFileURL {
                        try stageFile(url, suggested: suggested, preferredSuffix: nil)
                    } else {
                        guard SharedInboxFormat.isWebURL(url) else { throw Failure.unsupported }
                        let name = suggested.flatMap { SharedInboxFormat.isSafeFileName($0 + ".html") ? $0 : nil }
                            ?? "공유한 웹 링크"
                        let manifest = try SharedInboxManifest(kind: .webURL, originalName: name, url: url)
                        guard let html = manifest.webBookmarkHTML() else { throw Failure.unsupported }
                        try commit(manifest) { try html.write(to: $0) }
                    }
                })
            }
        }
    }

    private func stageFile(_ file: URL, suggested: String?, preferredSuffix: String?) throws {
        let hasScope = file.startAccessingSecurityScopedResource()
        defer { if hasScope { file.stopAccessingSecurityScopedResource() } }
        guard let size = SharedInboxFormat.regularFileSize(at: file), size > 0 else { throw Failure.unsupported }
        guard size <= SharedInboxFormat.maximumFileBytes else { throw Failure.fileTooLarge }
        let original = file.lastPathComponent
        let base = suggested.flatMap { SharedInboxFormat.isSafeFileName($0) ? $0 : nil } ?? original
        let suffix = [file.pathExtension, preferredSuffix ?? ""].first { BookFormat(fileExtension: $0) != nil }
        let name: String
        if BookFormat(fileExtension: (base as NSString).pathExtension) != nil {
            name = base
        } else if let suffix {
            name = base + "." + suffix
        } else {
            throw Failure.unsupported
        }
        guard SharedInboxFormat.isSafeFileName(name) else { throw Failure.unsupported }
        let manifest = try SharedInboxManifest(kind: .file, originalName: name)
        try commit(manifest) { try copyBounded(file, to: $0) }
    }

    private func copyBounded(_ source: URL, to destination: URL) throws {
        guard FileManager.default.createFile(atPath: destination.path, contents: nil) else { throw Failure.storage }
        let input = try FileHandle(forReadingFrom: source)
        defer { try? input.close() }
        let output = try FileHandle(forWritingTo: destination)
        defer { try? output.close() }
        var total = 0
        while let bytes = try input.read(upToCount: 256 * 1024), !bytes.isEmpty {
            total += bytes.count
            guard total <= SharedInboxFormat.maximumFileBytes else { throw Failure.fileTooLarge }
            try output.write(contentsOf: bytes)
        }
        guard total > 0 else { throw Failure.unsupported }
        try output.synchronize()
    }

    private func commit(_ item: SharedInboxManifest, writePayload: (URL) throws -> Void) throws {
        let manager = FileManager.default
        let inbox = container.appendingPathComponent(SharedInboxFormat.directoryName, isDirectory: true)
        try manager.createDirectory(at: inbox, withIntermediateDirectories: true)
        guard SharedInboxFormat.isRealDirectory(inbox) else { throw Failure.storage }

        // Process exit releases the lock, letting the next writer discard incomplete staging.
        let lock = open(inbox.appendingPathComponent(".writer-lock").path, O_CREAT | O_RDWR | O_NOFOLLOW, 0o600)
        guard lock >= 0 else { throw Failure.storage }
        defer { close(lock) }
        guard flock(lock, LOCK_EX | LOCK_NB) == 0 else { throw Failure.busy }

        let staging = inbox.appendingPathComponent(".staging", isDirectory: true)
        if manager.fileExists(atPath: staging.path) { try manager.removeItem(at: staging) }
        guard let slot = (0..<SharedInboxFormat.maximumItems)
            .map({ SharedInboxFormat.slot($0, in: inbox) })
            .first(where: { !manager.fileExists(atPath: $0.path) }) else { throw Failure.inboxFull }

        try manager.createDirectory(at: staging.appendingPathComponent(SharedInboxFormat.payloadDirectoryName),
                                    withIntermediateDirectories: true)
        defer { try? manager.removeItem(at: staging) }
        try writePayload(SharedInboxFormat.payload(for: item, in: staging))
        try SharedInboxFormat.encode(item).write(to: staging.appendingPathComponent(SharedInboxFormat.manifestFileName))
        try manager.moveItem(at: staging, to: slot)
    }
}

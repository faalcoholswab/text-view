import CryptoKit
import Foundation
import OSLog
import ReaderCore

enum CloudDriveUploadResult: Sendable, Equatable {
    case alreadyPresent
    case started
    case unavailable
}

struct CloudDriveAssetStatus: Sendable, Equatable {
    var state: BookCloudAssetState
    var downloadFailed = false
}

struct CloudDriveImport: Sendable {
    let file: URL
    let staging: URL
}

enum CloudDriveError: LocalizedError {
    case unavailable, accountChanged, digestMismatch

    var errorDescription: String? {
        switch self {
        case .unavailable: return String(localized: "iCloud Drive를 지금 사용할 수 없어요.")
        case .accountChanged: return String(localized: "iCloud 계정이 바뀌어 책 파일 동기화를 멈췄어요.")
        case .digestMismatch: return String(localized: "내려받은 책 파일이 손상되어 가져오지 않았어요. 다시 내려받아 주세요.")
        }
    }
}

actor ICloudDriveAssetService {
    static let folderName = "LibraryAssets"
    private static let stagingPrefixes = ["CloudImport-", "CloudUpload-"]

    private static let logger = Logger(subsystem: "com.local.textview", category: "cloud-sync")
    private let containerIdentifier: String
    private let accountToken: Data
    private let visibility: CloudSyncVisibility
    private var cachedDirectory: URL?
    private var isActive = true

    init(containerIdentifier: String, accountToken: Data, visibility: CloudSyncVisibility) {
        self.containerIdentifier = containerIdentifier
        self.accountToken = accountToken
        self.visibility = visibility
    }

    func invalidate() {
        isActive = false
        cachedDirectory = nil
    }

    static func removeLeftovers(createdBefore processStart: Date) {
        let manager = FileManager.default
        let temporary = manager.temporaryDirectory
        guard let items = try? manager.contentsOfDirectory(
            at: temporary, includingPropertiesForKeys: [.creationDateKey]
        ) else { return }
        for item in items where stagingPrefixes.contains(where: { item.lastPathComponent.hasPrefix($0) }) {
            guard let created = try? item.resourceValues(forKeys: [.creationDateKey]).creationDate,
                  created < processStart else { continue }
            try? manager.removeItem(at: item)
        }
    }

    private func directory() throws -> URL {
        guard isActive else { throw CancellationError() }
        guard CloudSyncEntitlementProbe.currentUbiquityToken() == accountToken else {
            cachedDirectory = nil
            throw CloudDriveError.accountChanged
        }
        if let cachedDirectory { return cachedDirectory }
        guard let container = FileManager.default.url(forUbiquityContainerIdentifier: containerIdentifier) else {
            throw CloudDriveError.unavailable
        }
        let folder = container.appendingPathComponent("Documents", isDirectory: true)
            .appendingPathComponent(Self.folderName, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        cachedDirectory = folder
        return folder
    }

    func statuses(of names: [String]) throws -> [String: CloudDriveAssetStatus] {
        let folder = try directory()
        var result: [String: CloudDriveAssetStatus] = [:]
        for name in names where Self.isAssetName(name) { result[name] = status(of: name, in: folder) }
        return result
    }

    private func status(of name: String, in folder: URL) -> CloudDriveAssetStatus {
        var url = folder.appendingPathComponent(name)
        // Before iOS 18 a file that is not downloaded shows up as a `.<name>.icloud` placeholder.
        let placeholder = folder.appendingPathComponent(".\(name).icloud")
        let manager = FileManager.default
        guard manager.fileExists(atPath: url.path) || manager.fileExists(atPath: placeholder.path) else {
            return CloudDriveAssetStatus(state: .localOnly)
        }
        url.removeAllCachedResourceValues()
        let keys: Set<URLResourceKey> = [
            .ubiquitousItemDownloadingStatusKey, .ubiquitousItemIsDownloadingKey,
            .ubiquitousItemIsUploadingKey, .ubiquitousItemIsUploadedKey, .ubiquitousItemDownloadingErrorKey,
        ]
        guard let values = try? url.resourceValues(forKeys: keys) else { return CloudDriveAssetStatus(state: .inCloudNotDownloaded) }
        let failed = values.ubiquitousItemDownloadingError != nil
        if values.ubiquitousItemIsUploading == true || values.ubiquitousItemIsUploaded == false {
            return CloudDriveAssetStatus(state: .uploading, downloadFailed: failed)
        }
        if values.ubiquitousItemIsDownloading == true { return CloudDriveAssetStatus(state: .downloading) }
        switch values.ubiquitousItemDownloadingStatus {
        case .some(.current), .some(.downloaded): return CloudDriveAssetStatus(state: .downloaded)
        default: return CloudDriveAssetStatus(state: .inCloudNotDownloaded, downloadFailed: failed)
        }
    }

    func upload(_ book: Book, stillPublic: @Sendable () async -> Bool) async throws -> CloudDriveUploadResult {
        guard !book.isSecretVault, book.storageMode == .copied, let digest = book.contentSHA256,
              let name = CloudSyncBookKey.assetFileName(
                  contentSHA256: digest, fileExtension: (book.relativePath as NSString).pathExtension
              ) else { return .unavailable }
        let folder = try directory()
        guard status(of: name, in: folder).state == .localOnly else { return .alreadyPresent }
        let source = try BookFileAccess.managedURL(for: book)
        let manager = FileManager.default
        let staging = manager.temporaryDirectory.appendingPathComponent("CloudUpload-\(UUID().uuidString)", isDirectory: true)
        try manager.createDirectory(at: staging, withIntermediateDirectories: true)
        defer { try? manager.removeItem(at: staging) }
        let copy = staging.appendingPathComponent(name)
        try manager.copyItem(at: source, to: copy)
        guard let identity = try FileIdentity(of: copy),
              let actual = try FileDigest.sha256(at: copy, byteCount: identity.size),
              actual.map({ String(format: "%02x", $0) }).joined() == digest.lowercased() else {
            return .unavailable
        }
        guard await stillPublic() else { return .unavailable }
        let target = try directory().appendingPathComponent(name)
        guard status(of: name, in: folder).state == .localOnly else { return .alreadyPresent }
        let key = CloudSyncBookKey.make(contentSHA256: digest, bookID: book.id)
        let published = try visibility.ifPublic(key) {
            try manager.setUbiquitous(true, itemAt: copy, destinationURL: target)
        }
        return published ? .started : .unavailable
    }

    func startDownload(_ name: String) throws {
        guard Self.isAssetName(name) else { throw CloudDriveError.unavailable }
        try FileManager.default.startDownloadingUbiquitousItem(at: directory().appendingPathComponent(name))
    }

    func evict(_ name: String) throws {
        guard Self.isAssetName(name) else { return }
        try FileManager.default.evictUbiquitousItem(at: directory().appendingPathComponent(name))
    }

    func removeWithdrawn(_ name: String) throws -> Bool {
        guard Self.isAssetName(name) else { return true }
        let folder = try directory()
        let key = CloudSyncBookKey.make(contentSHA256: String(name.prefix(64)), bookID: UUID())
        return try visibility.ifNoPublicCopy(key) {
            let placeholder = folder.appendingPathComponent(".\(name).icloud")
            for url in [folder.appendingPathComponent(name), placeholder] where FileManager.default.fileExists(atPath: url.path) {
                var coordinationError: NSError?
                var removeError: Error?
                NSFileCoordinator(filePresenter: nil).coordinate(writingItemAt: url, options: .forDeleting, error: &coordinationError) { target in
                    do { try FileManager.default.removeItem(at: target) } catch { removeError = error }
                }
                if let failure = coordinationError.map({ $0 as Error }) ?? removeError { throw failure }
            }
        }
    }

    func importCopy(of name: String, title: String) throws -> CloudDriveImport? {
        guard Self.isAssetName(name) else { return nil }
        let folder = try directory()
        guard status(of: name, in: folder).state == .downloaded else { return nil }
        let source = folder.appendingPathComponent(name)
        let manager = FileManager.default
        let staging = manager.temporaryDirectory.appendingPathComponent("CloudImport-\(UUID().uuidString)", isDirectory: true)
        try manager.createDirectory(at: staging, withIntermediateDirectories: true)
        let safeTitle = String(title.map { "/:\\".contains($0) ? "_" : $0 }.prefix(120))
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let suffix = (name as NSString).pathExtension
        let fileName = (safeTitle.isEmpty || safeTitle.hasPrefix(".") ? "iCloud 책" : safeTitle)
            + (suffix.isEmpty ? "" : ".\(suffix)")
        let target = staging.appendingPathComponent(fileName)
        do {
            var coordinationError: NSError?
            var copyError: Error?
            NSFileCoordinator(filePresenter: nil).coordinate(readingItemAt: source, options: [], error: &coordinationError) { url in
                do { try manager.copyItem(at: url, to: target) } catch { copyError = error }
            }
            if let failure = coordinationError.map({ $0 as Error }) ?? copyError { throw failure }
            let expected = String(name.prefix(64))
            guard try Self.sha256(of: target) == expected else { throw CloudDriveError.digestMismatch }
        } catch {
            try? manager.removeItem(at: staging)
            throw error
        }
        return CloudDriveImport(file: target, staging: staging)
    }

    func discard(_ item: CloudDriveImport) {
        try? FileManager.default.removeItem(at: item.staging)
    }

    private static func sha256(of url: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var hasher = SHA256()
        while let chunk = try handle.read(upToCount: 1 << 20), !chunk.isEmpty {
            hasher.update(data: chunk)
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    // `<64 hex>.<ext>` only, so a name from a record can never point outside the folder.
    static func isAssetName(_ name: String) -> Bool {
        let parts = name.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count <= 2, let digest = parts.first, digest.utf8.count == 64,
              digest.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }) else { return false }
        return parts.count == 1 || parts[1].allSatisfy { $0.isLetter || $0.isNumber }
    }
}

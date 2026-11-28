import ArchiveKit
import Foundation
import ReaderCore
import RemoteKit
import SwiftUI

struct RemoteStreamRequest: Sendable {
    let server: RemoteServer
    let item: RemoteItem
    let smbTransport: (any SMBTransport)?

    init(server: RemoteServer, item: RemoteItem, smbTransport: (any SMBTransport)? = nil) {
        self.server = server
        self.item = item
        self.smbTransport = smbTransport
    }
}

struct OpenRemoteStreamAction: Sendable {
    fileprivate let present: @MainActor @Sendable (RemoteStreamRequest) -> Void

    init(_ present: @escaping @MainActor @Sendable (RemoteStreamRequest) -> Void) {
        self.present = present
    }

    @MainActor
    func callAsFunction(_ request: RemoteStreamRequest) { present(request) }
}

private enum OpenRemoteStreamKey: EnvironmentKey {
    static let defaultValue = OpenRemoteStreamAction { _ in }
}

extension EnvironmentValues {
    var openRemoteStream: OpenRemoteStreamAction {
        get { self[OpenRemoteStreamKey.self] }
        set { self[OpenRemoteStreamKey.self] = newValue }
    }
}

enum RemoteStreaming {
    static let representationChangedMessage = String(localized: "읽는 동안 원격 파일이 변경되었어요. 다시 열어 주세요.")

    static func isStreamable(_ item: RemoteItem) -> Bool {
        guard !item.isDirectory else { return false }
        let ext = item.fileExtension ?? (item.name as NSString).pathExtension
        return ["cbz", "zip"].contains(ext.lowercased())
    }

    static func isStreamable(_ item: RemoteItem, on server: RemoteServer) -> Bool {
        guard isStreamable(item) else { return false }
        switch server.kind {
        case .webDAV: return true
        case .smb: return RemoteLibraryCapabilities.supportsSMB
        case .komga, .kavita: return item.fileExtension != nil // The catalog's format, not a title suffix.
        case .opds: return false
        }
    }

    @MainActor
    static func open(_ request: RemoteStreamRequest, servers: RemoteServerStore) async throws -> RemoteStreamedComic {
        let server = request.server
        let item = request.item
        guard isStreamable(item, on: server) else { throw RemoteLibraryError.invalidItem(item.id.key) }
        guard item.id.serverID == server.id else { throw RemoteLibraryError.serverMismatch }
        let reader: RemoteRangeReader
        switch server.kind {
        case .smb:
            guard let transport = request.smbTransport else { throw RemoteLibraryError.unsupportedBackend(.smb) }
            let credential = try await servers.credential(for: server)
            reader = try await RemoteRangeReader.openSMB(item.id, on: server, credential: credential, transport: transport)
        case .webDAV, .komga, .kavita:
            let library = try await servers.makeLibrary(for: server)
            guard let httpLibrary = library as? any RemoteHTTPDownloadLibrary else {
                throw RemoteLibraryError.unsupportedBackend(server.kind)
            }
            reader = try await RemoteRangeReader.openHTTP(item.id, on: server, library: httpLibrary)
        case .opds:
            throw RemoteLibraryError.unsupportedBackend(.opds)
        }
        let source = RemoteRandomAccessByteSource(byteCount: reader.byteCount) { offset, count in
            try await reader.read(at: offset, count: count)
        }
        let archive = try await RemoteRandomAccessByteSource.withBlockingIO {
            try ComicArchive(remoteSource: source)
        }
        return RemoteStreamedComic(archive: archive, reader: reader)
    }

    static func transportMessage(for error: Error) -> String? {
        switch error {
        case let error as RemoteRangeError:
            switch error {
            case .rangeNotSupported: return String(localized: "이 서버는 부분 읽기를 지원하지 않아요. 파일을 다운로드해서 열어 주세요.")
            case .representationChanged: return representationChangedMessage
            case .unknownSize: return String(localized: "서버에서 원격 파일의 크기를 알려 주지 않았어요.")
            case .invalidRead: return String(localized: "원격 파일에서 요청한 위치를 읽을 수 없어요.")
            }
        case is RemoteLibraryError:
            return RemoteErrorText.message(for: error)
        default:
            return nil
        }
    }

    static func openMessage(for error: Error) -> String {
        if let message = transportMessage(for: error) { return message }
        if error is ArchiveOpenError || error is ArchiveReadError || error is FileImportError {
            return RemoteErrorText.message(for: ComicArchive.importError(for: error))
        }
        return RemoteErrorText.message(for: error)
    }
}

extension ComicArchive {
    init(remoteSource: RemoteRandomAccessByteSource) throws {
        let reader = try ZipArchiveReader(source: remoteSource, limits: .comicBook)
        let pages = try reader.imagePages()
        guard !pages.isEmpty else { throw FileImportError.comicWithoutImages }
        self.reader = reader
        self.pages = pages
    }
}

/// An opened stream and the snapshot it reads, whose invalidation the viewer observes.
struct RemoteStreamedComic: Sendable {
    let archive: ComicArchive
    let reader: RemoteRangeReader
}

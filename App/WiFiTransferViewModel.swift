import CoreImage
import CoreImage.CIFilterBuiltins
import Foundation
import MonetizationKit
import Observation
import ReaderCore
import TransferKit
import UIKit

/// The metadata backup download was refused because Wi-Fi download is Pro.
private struct WiFiDownloadRequiresPro: LocalizedError {
    var errorDescription: String? {
        String(localized: "Wi-Fi로 내려받기는 Pro 기능이에요. 파일 보내기는 무료로 쓸 수 있어요.")
    }
}

@MainActor
@Observable
final class WiFiTransferViewModel: Identifiable {
    let id = UUID()

    struct HistoryEntry: Identifiable {
        let id = UUID()
        let filename: String
        let byteCount: UInt64
        let date = Date()
        let succeeded: Bool
        let message: String
    }

    private(set) var isRunning = false
    private(set) var address: String?
    private(set) var connectionQR: UIImage?
    private(set) var pin: String?
    private(set) var status = String(localized: "전송이 꺼져 있어요.")
    private(set) var error: String?
    private(set) var history: [HistoryEntry] = []

    var canReissuePIN: Bool { isRunning && pin == nil && server?.canReissuePIN == true }

    // The temp directory and idle timer are shared even if two scenes show the sheet.
    private static var workspaceInUse = false
    private static let temporaryDirectory = FileManager.default.temporaryDirectory
        .appendingPathComponent("WiFiTransfer", isDirectory: true)
    private static let stopped = String(localized: "Wi-Fi 전송이 중지되었어요.")
    nonisolated private static let stoppedWireMessage = "Wi-Fi 전송이 중지되었어요."
    private static let libraryUnavailable = String(localized: "서재 저장소를 열 수 없어요. 서재 탭에서 다시 열어 주세요.")
    private static let noAddress = String(localized: "연결 주소를 찾지 못했어요. 이 기기를 Wi-Fi에 연결한 뒤 다시 시도해 주세요.")
    private static let qrContext = CIContext()

    private let library: LibrarySession
    @ObservationIgnored private var server: WiFiTransferServer?
    @ObservationIgnored private var session: UUID?
    /// Whether this transfer holds `ReaderScreenAwake`, so each start releases it exactly once.
    @ObservationIgnored private var holdsScreenAwake = false
    @ObservationIgnored private var pendingImport: (id: UUID, task: Task<TransferUploadOutcome, Never>)?

    init(library: LibrarySession) {
        self.library = library
    }

    func start() {
        guard !isRunning else { return }
        error = nil
        guard library.canWrite else { error = Self.libraryUnavailable; return }
        guard !Self.workspaceInUse else {
            error = String(localized: "이전 전송을 정리 중이거나 다른 창에서 전송 중이에요. 잠시 뒤 다시 시도해 주세요.")
            return
        }
        guard let wifiAddress = WiFiTransferServer.localWiFiIPv4Address() else { error = Self.noAddress; return }
        do {
            try Self.removeTemporaryFiles()
            try FileManager.default.createDirectory(at: Self.temporaryDirectory, withIntermediateDirectories: true)
        } catch {
            self.error = String(localized: "전송용 임시 폴더를 준비하지 못했어요. 기기의 여유 공간을 확인해 주세요.")
            return
        }

        let current = UUID()
        Self.workspaceInUse = true
        session = current
        let auth = TransferSessionAuth(pinDidChange: { [weak self] newPIN in
            Task { @MainActor in
                guard let self, self.session == current else { return }
                self.server?.pinDidChange(newPIN)
                // Read the newest PIN rather than replaying potentially reordered callbacks.
                self.pin = self.server?.pin
            }
        })
        let router = TransferHTTPRouter(
            auth: auth,
            policy: UploadPolicy(allowedExtensions: Set(BookFormat.importableExtensions), maxBytes: 2 * 1024 * 1024 * 1024),
            temporaryDirectory: Self.temporaryDirectory,
            library: transferProvider(session: current),
            downloadRegistry: WiFiTransferVaultAccess.downloads
        ) { [weak self] file in
            guard let self else { return .rejected(message: Self.stoppedWireMessage) }
            return await handleUpload(file, session: current)
        }
        let server = WiFiTransferServer(wifiAddress: wifiAddress, auth: auth, router: router) { [weak self] state in
            guard let self, session == current else { return }
            updateState(state)
        }
        self.server = server
        status = String(localized: "Wi-Fi 전송을 시작하는 중이에요…")
        isRunning = true
        if !holdsScreenAwake {
            holdsScreenAwake = true
            ReaderScreenAwake.acquire()
        }
        server.start()
        pin = self.server?.pin
    }

    func reissuePIN() {
        guard let server else { return }
        server.reissuePIN()
        pin = server.pin
    }

    func stop() {
        guard let server else { return }
        session = nil
        self.server = nil
        let draining = server.stop()
        isRunning = false
        address = nil
        connectionQR = nil
        pin = nil
        status = Self.stopped
        if holdsScreenAwake {
            holdsScreenAwake = false
            ReaderScreenAwake.release()
        }

        if draining.isEmpty {
            Self.releaseWorkspace()
        } else {
            // The importer and router may still be unwinding file I/O after cancellation.
            Task {
                for task in draining { await task.value }
                Self.releaseWorkspace()
            }
        }
    }

    private func updateState(_ state: WiFiTransferServer.State) {
        switch state {
        case let .ready(ipv4, port):
            let url = "http://\(ipv4):\(port)"
            connectionQR = Self.makeConnectionQR(url)
            address = url
            status = String(localized: "파일을 보내고 받을 준비가 되었어요.")
        case let .waiting(message):
            address = nil
            connectionQR = nil
            status = message
        case let .failed(message):
            stop()
            error = message
        case .idleTimeout:
            stop()
            status = String(localized: "한동안 사용하지 않아 전송을 껐어요")
        }
    }

    private static func makeConnectionQR(_ url: String) -> UIImage? {
        let filter = CIFilter.qrCodeGenerator()
        filter.message = Data(url.utf8)
        guard let image = filter.outputImage,
              let pixels = qrContext.createCGImage(image, from: image.extent) else { return nil }
        return UIImage(cgImage: pixels)
    }

    private func transferProvider(session current: UUID) -> TransferLibraryProvider {
        TransferLibraryProvider(
            listBooks: { [weak self] in
                guard let self else { throw CancellationError() }
                return try await self.listTransferBooks(session: current)
            },
            openBook: { [weak self] id in
                guard let self else { throw CancellationError() }
                return try await self.openTransferBook(id, session: current)
            },
            backupMetadata: { [weak self] in
                guard let self else { throw CancellationError() }
                return try await self.transferBackup(session: current)
            }
        )
    }

    private func requireTransferSession(_ current: UUID) throws {
        try Task.checkCancellation()
        guard session == current else { throw CancellationError() }
    }

    /// Downloading books and the metadata backup over Wi-Fi is Pro; uploading stays free.
    private var allowsDownload: Bool { ProAccessSnapshot.shared.allows(.wifiDownload) }

    private func listTransferBooks(session current: UUID) async throws -> [TransferLibraryBook] {
        try requireTransferSession(current)
        // Without Pro the browser shows an empty download list; uploads keep working.
        guard allowsDownload else { return [] }
        let store = try await library.store()
        let books = try await store.wifiTransferBooks()
        try requireTransferSession(current)
        return books.filter { self.library.canPresent($0) }.map(\.wifiTransferEntry)
    }

    private func openTransferBook(_ id: UUID, session current: UUID) async throws -> TransferBookDownload? {
        try requireTransferSession(current)
        guard allowsDownload else { return nil }
        let store = try await library.store()
        let opened = try await store.openWiFiTransferBook(id)
        try requireTransferSession(current)
        guard let opened, library.canPresent(opened.book) else { return nil }
        return opened.download
    }

    private func transferBackup(session current: UUID) async throws -> Data {
        try requireTransferSession(current)
        guard allowsDownload else { throw WiFiDownloadRequiresPro() }
        // Wi-Fi exports metadata only; neither reading history nor vault books are served over LAN.
        let saved = UserDefaults.standard.data(forKey: "textview.viewer-settings.v1")
        let settings = saved.flatMap { try? JSONDecoder().decode(ViewerSettings.self, from: $0) } ?? ViewerSettings()
        let store = try await library.store()
        let snapshot = try await store.backup(settings: settings, readingStats: nil, includeVault: false)
        try requireTransferSession(current)
        return try await ImportContentValidator.offWriter { try snapshot.encodedJSON() }
    }

    private func handleUpload(_ file: TransferUploadedFile, session current: UUID) async -> TransferUploadOutcome {
        guard session == current, !Task.isCancelled, let server else { return .rejected(message: Self.stoppedWireMessage) }
        let predecessor = pendingImport?.task
        let id = UUID()
        server.beginUploadActivity(id)
        server.renewIdleDeadline()
        defer {
            server.renewIdleDeadline()
            server.finishUploadActivity(id)
        }
        let task = Task {
            _ = await predecessor?.value
            defer {
                if pendingImport?.id == id { pendingImport = nil }
            }
            guard session == current, !Task.isCancelled else { return TransferUploadOutcome.rejected(message: Self.stoppedWireMessage) }
            return await importUpload(file)
        }
        pendingImport = (id, task)
        return await withTaskCancellationHandler {
            await task.value
        } onCancel: {
            task.cancel()
        }
    }

    private func importUpload(_ file: TransferUploadedFile) async -> TransferUploadOutcome {
        let outcome: TransferUploadOutcome
        let historyMessage: String
        do {
            let store = try await library.store()
            try Task.checkCancellation()
            _ = try await FileImportService.importFile(file.fileURL, origin: .picker, replacing: nil, into: store)
            await library.refreshInventory()
            library.refreshCatalog()
            outcome = .accepted(message: "서재에 추가했어요.")
            historyMessage = String(localized: "서재에 추가했어요.")
        } catch let error as FileImportError {
            outcome = .rejected(message: error.wireDescription)
            historyMessage = error.errorDescription ?? String(localized: "파일을 가져오지 못했어요.")
        } catch is CancellationError {
            outcome = .rejected(message: Self.stoppedWireMessage)
            historyMessage = Self.stopped
        } catch {
            outcome = .rejected(message: "서재에 파일을 추가하지 못했어요.")
            historyMessage = String(localized: "서재에 파일을 추가하지 못했어요.")
        }

        let succeeded: Bool
        switch outcome {
        case .accepted: succeeded = true
        case .rejected: succeeded = false
        }
        history.insert(HistoryEntry(filename: file.originalFileName, byteCount: file.byteCount,
                                    succeeded: succeeded, message: historyMessage), at: 0)
        if history.count > 50 { history.removeLast() }
        return outcome
    }

    private static func removeTemporaryFiles() throws {
        do { try FileManager.default.removeItem(at: temporaryDirectory) }
        catch let error as NSError where LibraryPaths.isMissing(error) {}
    }

    private static func releaseWorkspace() {
        try? removeTemporaryFiles()
        workspaceInUse = false
    }
}

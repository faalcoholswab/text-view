import Foundation
import Observation
import SwiftUI

@MainActor
struct SettingsStorageView: View {
    let library: LibrarySession
    let storage: SettingsCacheState
    @State private var confirmsClear = false

    var body: some View {
        Form {
            if library.status.failure != nil {
                Section {
                    Label(library.status.label, systemImage: "exclamationmark.triangle")
                }
            }
            cacheSection
            installedContentSection
        }
        .navigationTitle("저장공간 및 캐시")
        .navigationBarTitleDisplayMode(.inline)
        .task { await storage.refresh() }
        .confirmationDialog("캐시를 비울까요?", isPresented: $confirmsClear, titleVisibility: .visible) {
            Button("비우기", role: .destructive) { Task { await storage.refresh(clearing: true) } }
            Button("취소", role: .cancel) {}
        } message: {
            Text("썸네일, AI 결과, 변환한 책 사본과 PDF 인식 결과를 지워요. 원본 책, 읽기 기록, 가져온 모델과 글꼴, 용어집은 그대로예요.")
        }
    }

    private var cacheSection: some View {
        Section {
            LabeledContent("썸네일 캐시", value: storage.size(storage.usage?.thumbnails))
            LabeledContent("선명화 캐시", value: storage.size(storage.usage?.superResolution))
            LabeledContent("컷 감지 캐시", value: storage.size(storage.usage?.panels))
            LabeledContent("번역 캐시", value: storage.size(storage.usage?.translations))
            LabeledContent("변환 도서 캐시", value: storage.size(storage.usage?.convertedBooks))
            LabeledContent("PDF OCR 캐시", value: storage.size(storage.usage?.pdfOCR))
            LabeledContent("본문 검색 캐시", value: storage.size(storage.usage?.searchSignatures))
            Button("캐시 비우기", role: .destructive) { confirmsClear = true }
                .disabled(storage.isBusy)
        } header: {
            Text("캐시")
        } footer: {
            if storage.clearFailed {
                Text("일부 캐시를 비우지 못했어요. 다시 시도해 주세요.")
            } else {
                Text("캐시는 필요할 때 다시 만들어요. 변환 도서 캐시는 최대 1 GB예요. 비밀 서재 책의 변환·인식·AI 결과는 캐시 파일로 저장하지 않아요.")
            }
        }
    }

    private var installedContentSection: some View {
        let fonts = UserFontManager.shared
        return Section("가져온 항목") {
            NavigationLink {
                AIModelSettingsView()
            } label: {
                LabeledContent("Core ML 모델", value: SettingsCacheState.bytes(OnDemandMLModelStore.shared.totalBytes))
            }
            LabeledContent("사용자 글꼴", value: fonts.isReady
                ? SettingsCacheState.bytes(fonts.records.reduce(0) { $0 + Int64($1.sizeBytes) })
                : String(localized: "계산 중…"))
        }
    }
}

@MainActor
@Observable
final class SettingsCacheState {
    struct Usage: Sendable {
        let thumbnails: Int64?
        let superResolution: Int64
        let panels: Int64
        let translations: Int64
        let convertedBooks: Int64?
        let pdfOCR: Int64?
        let searchSignatures: Int64?

        var total: Int64? {
            guard let thumbnails, let convertedBooks, let pdfOCR, let searchSignatures else { return nil }
            return thumbnails + superResolution + panels + translations + convertedBooks + pdfOCR + searchSignatures
        }
    }

    private(set) var usage: Usage?
    private(set) var isBusy = false
    private(set) var isClearing = false
    private(set) var clearFailed = false

    var cacheSummary: String {
        guard let total = usage?.total else { return size(nil) }
        return String(localized: "캐시 \(Self.bytes(total))")
    }

    func size(_ bytes: Int64?) -> String {
        if isClearing { return String(localized: "비우는 중…") }
        if let bytes { return Self.bytes(bytes) }
        return usage == nil ? String(localized: "계산 중…") : String(localized: "확인할 수 없음")
    }

    static func bytes(_ bytes: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }

    func refresh(clearing: Bool = false) async {
        guard !isBusy else { return }
        isBusy = true
        isClearing = clearing
        defer {
            isBusy = false
            isClearing = false
        }
        if clearing {
            clearFailed = false
            do { try await ComicSuperResolutionService.shared.clearCaches() } catch { clearFailed = true }
            do { try await ComicPanelDetector.shared.clearCache() } catch { clearFailed = true }
            do { try await BookTranslationCache.shared.clear() } catch { clearFailed = true }
            do { try await PDFOCRReflowService.shared.clearCache() } catch { clearFailed = true }
            let failed = await Task.detached(priority: .utility) {
                var failed = false
                #if canImport(libarchive)
                do { try ArchiveEntryDiskCache.shared.purgeAll() } catch { failed = true }
                #endif
                do { try TextPaginationDiskCache.shared.purge() } catch { failed = true }
                do { try CoverStore.clearDerivedCache() } catch { failed = true }
                RemoteImportService.removeLeftovers()
                do { try ConvertedBookStore.clearCache() } catch { failed = true }
                do { try LibrarySearchSignatureStore.clearCache() } catch { failed = true }
                return failed
            }.value
            clearFailed = clearFailed || failed
        }
        usage = await Task.detached(priority: .utility) {
            Usage(
                thumbnails: (try? CoverStore.derivedCacheSize()).map { Int64(clamping: $0) },
                superResolution: ComicSRDiskCache.usage(),
                panels: ComicPanelDetector.diskUsage(),
                translations: BookTranslationCache.usage(),
                convertedBooks: try? SettingsCacheFiles.convertedBooks.size(),
                pdfOCR: try? SettingsCacheFiles.pdfOCRSize(),
                searchSignatures: try? SettingsCacheFiles.searchSignatures.size()
            )
        }.value
    }
}

private struct SettingsCacheFiles: Sendable {
    static let convertedBooks = Self(directoryName: "ConvertedBooks", fileExtension: "epub")
    static let searchSignatures = Self(
        directoryName: LibrarySearchSignatureStore.directoryName, fileExtension: LibrarySearchSignatureStore.fileExtension
    )
    static let currentOCR = Self(directoryName: "PDFOCR-v2", fileExtension: "txt")
    static let legacyOCR = Self(directoryName: "PDFOCR-v1", fileExtension: "txt")
    private let directoryName: String
    private let fileExtension: String

    static func pdfOCRSize() throws -> Int64 {
        try currentOCR.size() + legacyOCR.size()
    }

    func entries() throws -> [URL] {
        let manager = FileManager.default
        let root = try manager.url(for: .cachesDirectory, in: .userDomainMask, appropriateFor: nil, create: false)
            .resolvingSymlinksInPath().standardizedFileURL
        let directory = root.appendingPathComponent(directoryName, isDirectory: true)
        guard directory.resolvingSymlinksInPath().path == directory.path else {
            throw CocoaError(.fileReadNoPermission)
        }
        let keys: Set<URLResourceKey> = [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey]
        do {
            return try manager.contentsOfDirectory(at: directory, includingPropertiesForKeys: Array(keys), options: [.skipsHiddenFiles])
                .filter { file in
                    guard file.pathExtension == fileExtension else { return false }
                    do {
                        let values = try file.resourceValues(forKeys: keys)
                        return values.isRegularFile == true && values.isSymbolicLink != true
                    } catch let error as NSError where LibraryPaths.isMissing(error) {
                        return false
                    }
                }
        } catch let error as NSError where LibraryPaths.isMissing(error) {
            return []
        }
    }

    func size() throws -> Int64 {
        try entries().reduce(0) { total, file in
            do { return total + Int64(try file.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0) }
            catch let error as NSError where LibraryPaths.isMissing(error) { return total }
        }
    }

}

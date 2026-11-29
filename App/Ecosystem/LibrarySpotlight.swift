import CoreSpotlight
import Foundation
import Observation
import OSLog
import ReaderCore
import SwiftUI
import UniformTypeIdentifiers

@MainActor
@Observable
final class LibrarySpotlight {
    static let shared = LibrarySpotlight()
    private static let indexName = "com.local.textview.library"
    private static let identifierPrefix = "book:"
    private static let logger = Logger(subsystem: "com.local.textview", category: "spotlight")
    private static let purgeMarker = URL.applicationSupportDirectory.appendingPathComponent("LibrarySpotlightPurge.pending")

    struct OpenRequest: Equatable {
        let id = UUID()
        let bookID: UUID
    }

    private(set) var pendingOpen: OpenRequest?
    @ObservationIgnored private lazy var index = CSSearchableIndex(name: LibrarySpotlight.indexName)
    @ObservationIgnored private var indexed: [UUID: Entry]?
    @ObservationIgnored private var needsSync = false
    @ObservationIgnored private var syncTask: Task<Void, Never>?
    @ObservationIgnored private var purgeGeneration = 0

    private struct Entry: Equatable {
        let title: String
        let author: String?
        let format: BookFormat

        init(_ book: Book) {
            title = book.title
            author = book.author
            format = book.format
        }

        func item(identifier: String, domain: String) -> CSSearchableItem {
            let attributes = CSSearchableItemAttributeSet(contentType: .content)
            let formatName = format.localizedDisplayName
            attributes.title = title
            attributes.authorNames = author.map { [$0] }
            attributes.keywords = format.fileExtensions + [formatName] + (author.map { [$0] } ?? [])
            attributes.contentDescription = [author, formatName].compactMap { $0 }.joined(separator: " · ")
            let item = CSSearchableItem(uniqueIdentifier: identifier, domainIdentifier: domain, attributeSet: attributes)
            item.expirationDate = .distantFuture
            return item
        }
    }

    func receive(_ activity: NSUserActivity, privacyLock: PrivacyLockManager) {
        guard !privacyLock.checkedInitialStorage || !privacyLock.isEnabled,
              let identifier = activity.userInfo?[CSSearchableItemActivityIdentifier] as? String,
              identifier.hasPrefix(Self.identifierPrefix),
              let id = UUID(uuidString: String(identifier.dropFirst(Self.identifierPrefix.count))) else { return }
        pendingOpen = OpenRequest(bookID: id)
    }

    func takeOpenRequest() -> UUID? {
        defer { pendingOpen = nil }
        return pendingOpen?.bookID
    }

    func requirePurge() throws {
        let marker = Self.purgeMarker
        try FileManager.default.createDirectory(at: marker.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data().write(to: marker, options: .atomic)
        purgeGeneration += 1
        pendingOpen = nil
        needsSync = true
    }

    func synchronize(library: LibrarySession, privacyLock: PrivacyLockManager) {
        if privacyLock.checkedInitialStorage, privacyLock.isEnabled { pendingOpen = nil }
        needsSync = true
        guard syncTask == nil else { return }
        syncTask = Task {
            defer { syncTask = nil }
            while needsSync {
                needsSync = false
                do {
                    try await purgeIfRequired(privacyLock: privacyLock)
                } catch {
                    indexed = nil
                    Self.logger.error("Spotlight privacy purge pending: \(String(describing: error), privacy: .private)")
                    // Spotlight errors can outlast the activation that requested the purge.
                    do { try await Task.sleep(for: .seconds(10)) }
                    catch { return }
                    needsSync = true
                    continue
                }
                guard !needsSync, CSSearchableIndex.isIndexingAvailable() else { continue }
                do {
                    try await reconcile(library: library, privacyLock: privacyLock)
                } catch {
                    indexed = nil
                    Self.logger.error("Spotlight library sync failed: \(String(describing: error), privacy: .private)")
                }
            }
        }
    }

    private func purgeIfRequired(privacyLock: PrivacyLockManager) async throws {
        do {
            _ = try Data(contentsOf: Self.purgeMarker)
        } catch CocoaError.fileReadNoSuchFile {
            guard privacyLock.checkedInitialStorage, privacyLock.isEnabled, indexed?.isEmpty != true else { return }
            try requirePurge()
        }
        let generation = purgeGeneration
        try await index.deleteAllSearchableItems()
        indexed = [:]
        if purgeGeneration == generation {
            try FileManager.default.removeItem(at: Self.purgeMarker)
        }
    }

    private func reconcile(library: LibrarySession, privacyLock: PrivacyLockManager) async throws {
        guard !privacyLock.isEnabled, library.canWrite else { return }
        if indexed == nil {
            try await index.deleteAllSearchableItems()
            indexed = [:]
        }

        let desired: [UUID: Entry] = Dictionary(uniqueKeysWithValues: library.publicGrid.rows.lazy.compactMap { row in
            row.book.isSecretVault ? nil : (row.id, Entry(row.book))
        })
        let previous = indexed ?? [:]
        let removed = previous.keys.filter { desired[$0] == nil }
        if !removed.isEmpty {
            try await index.deleteSearchableItems(withIdentifiers: removed.map(Self.identifier))
            indexed = previous.filter { desired[$0.key] != nil }
        }

        // A catalog or lock update during deletion invalidates the pending additions.
        guard !privacyLock.isEnabled, !needsSync else { return }
        let changed = desired.compactMap { id, entry in
            previous[id] == entry ? nil : entry.item(identifier: Self.identifier(id), domain: Self.indexName)
        }
        if !changed.isEmpty { try await index.indexSearchableItems(changed) }
        indexed = desired
        if privacyLock.isEnabled { needsSync = true }
    }

    private static func identifier(_ id: UUID) -> String { identifierPrefix + id.uuidString }
}

@MainActor
private struct LibrarySpotlightModifier: ViewModifier {
    let library: LibrarySession
    let privacyLock: PrivacyLockManager
    @Environment(\.scenePhase) private var scenePhase

    private struct State: Equatable {
        let lockEnabled: Bool
        let lockChecked: Bool
        let libraryReady: Bool
        let catalogVersion: Int
    }

    func body(content: Content) -> some View {
        let state = State(
            lockEnabled: privacyLock.isEnabled, lockChecked: privacyLock.checkedInitialStorage,
            libraryReady: library.canWrite, catalogVersion: library.publicGrid.version
        )
        content
            .onChange(of: state, initial: true) { _, _ in synchronize() }
            .onChange(of: scenePhase) { _, phase in if phase == .active { synchronize() } }
            .onContinueUserActivity(CSSearchableItemActionType) {
                LibrarySpotlight.shared.receive($0, privacyLock: privacyLock)
            }
    }

    private func synchronize() {
        LibrarySpotlight.shared.synchronize(library: library, privacyLock: privacyLock)
    }
}

extension View {
    @MainActor
    func librarySpotlight(library: LibrarySession, privacyLock: PrivacyLockManager) -> some View {
        modifier(LibrarySpotlightModifier(library: library, privacyLock: privacyLock))
    }
}

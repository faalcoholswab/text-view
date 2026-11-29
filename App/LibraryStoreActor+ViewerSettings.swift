import Foundation
import ReaderCore
import SwiftData

/// What a reconcile did to the saved layers, and which scopes are still in use.
struct ViewerSettingsLayerReconciliation: Sendable {
    let plan: ViewerSettingsLayerLifecycle.Plan
    let liveKeys: Set<String>
}

enum ViewerSettingsLayerWriteError: Error {
    /// The layer's book is gone, or no book uses its series or folder any more; nothing was saved.
    case scopeUnused
}

extension LibraryStoreActor {
    /// Saved settings layers by `ViewerSettingsScope.storageKey`, after `reconcileViewerSettingsLayers`.
    /// Every layer read and write goes through the library context, so book deletion and backup
    /// restore change layers in their own saves and never meet a stale copy.
    func viewerSettingsOverrides() throws -> (rows: [String: Data], reconciled: ViewerSettingsLayerReconciliation) {
        let reconciled = try reconcileViewerSettingsLayers()
        return (try viewerSettingsOverrideRows(), reconciled)
    }

    /// The saved layers as they are, for a store that already holds the latest reconcile's result.
    func viewerSettingsOverrideRows() throws -> [String: Data] {
        var result: [String: Data] = [:]
        for record in try modelContext.fetch(FetchDescriptor<ViewerSettingsOverrideRecord>())
        where ViewerSettingsScope(storageKey: record.scopeKey) != nil {
            result[record.scopeKey] = record.settingsData
        }
        return result
    }

    /// Removes layers no book uses any more, moves a series layer after its books were renamed to
    /// another series, and records which books use each series and folder layer. The settings store
    /// applies the result to its uncommitted changes (`ViewerSettingsLayerChanges.following`).
    func reconcileViewerSettingsLayers() throws -> ViewerSettingsLayerReconciliation {
        let books = try viewerSettingsBookPlacements()
        let liveKeys = ViewerSettingsLayerLifecycle.liveKeys(books)
        let records = try modelContext.fetch(FetchDescriptor<ViewerSettingsOverrideRecord>())
        guard !records.isEmpty else { return .init(plan: .init(), liveKeys: liveKeys) }
        var byKey = Dictionary(records.map { ($0.scopeKey, $0) }, uniquingKeysWith: { first, _ in first })
        let plan = ViewerSettingsLayerLifecycle.plan(layers: byKey.mapValues(\.memberBookIDs), books: books)
        guard plan.changesLayers || !plan.members.isEmpty else { return .init(plan: plan, liveKeys: liveKeys) }
        for key in plan.removals {
            if let record = byKey.removeValue(forKey: key) { modelContext.delete(record) }
        }
        for (old, new) in plan.moves {
            guard let record = byKey.removeValue(forKey: old) else { continue }
            record.scopeKey = new
            record.updatedAt = Date()
            byKey[new] = record
        }
        for (key, members) in plan.members { byKey[key]?.memberBookIDs = members }
        try save()
        return .init(plan: plan, liveKeys: liveKeys)
    }

    private func viewerSettingsBookPlacements() throws -> [ViewerSettingsLayerLifecycle.BookPlacement] {
        var fetch = FetchDescriptor<BookRecord>()
        fetch.propertiesToFetch = [\.bookID, \.seriesTitle, \.folderID]
        return try modelContext.fetch(fetch).map {
            .init(bookID: $0.bookID, seriesTitle: $0.seriesTitle, folderID: $0.folderID)
        }
    }

    /// The books' saved layers, which a book deletion removes in its own save.
    func viewerSettingsOverrideRecords(forBooks ids: Set<UUID>) throws -> [ViewerSettingsOverrideRecord] {
        let keys = Set(ids.map { ViewerSettingsScope.book($0).storageKey })
        return try modelContext.fetch(FetchDescriptor<ViewerSettingsOverrideRecord>()).filter { keys.contains($0.scopeKey) }
    }

    /// Restores the layers of restored books, and the backup's series and folder layers those books
    /// use, into the library context, saved with the restore. `books` maps each backup book ID to
    /// the local book it restored into; it holds only books this restore may touch.
    func restoreViewerSettingsOverrides(
        _ entries: [LibraryBackupSnapshot.BookEntry], groups: [String: ViewerSettingsOverride],
        into books: [UUID: BookRecord]
    ) throws {
        let encoder = JSONEncoder()
        var restored: [String: Data] = [:]
        for entry in entries {
            guard let layer = entry.viewerSettingsOverride, let book = books[entry.bookID],
                  let data = try? encoder.encode(layer) else { continue }
            restored[ViewerSettingsScope.book(book.bookID).storageKey] = data
        }
        // A layer needs a permitted book using it in the backup (so a vault-only series stays out even
        // when a restored book keeps a same-named local series) and a restored book using it here.
        let sources = entries.filter { books[$0.bookID] != nil }.map {
            ViewerSettingsLayerLifecycle.BookPlacement(bookID: $0.bookID, seriesTitle: $0.seriesTitle, folderID: $0.folderID)
        }
        let destinations = books.values.map {
            ViewerSettingsLayerLifecycle.BookPlacement(bookID: $0.bookID, seriesTitle: $0.seriesTitle, folderID: $0.folderID)
        }
        let permitted = ViewerSettingsLayerLifecycle.restorableGroups(groups, usedBy: sources)
        for (key, layer) in ViewerSettingsLayerLifecycle.restorableGroups(permitted, usedBy: destinations) {
            if let data = try? encoder.encode(layer) { restored[key] = data }
        }
        guard !restored.isEmpty else { return }
        for record in try modelContext.fetch(FetchDescriptor<ViewerSettingsOverrideRecord>()) {
            guard let data = restored.removeValue(forKey: record.scopeKey) else { continue }
            record.settingsData = data
            record.updatedAt = Date()
        }
        for (key, data) in restored {
            modelContext.insert(ViewerSettingsOverrideRecord(scopeKey: key, settingsData: data))
        }
    }

    /// The layers for a backup of `books`: each book's own, and the series and folder layers those
    /// books use (no others, so a vault-only series stays out of a public backup). The saved rows
    /// have `uncommitted` changes (pending or failed writes, by storage key) laid over them.
    func viewerSettingsOverridesForBackup(
        _ books: [BookRecord], uncommitted: [String: ViewerSettingsOverride?]
    ) throws -> (books: [UUID: ViewerSettingsOverride], groups: [String: ViewerSettingsOverride]) {
        let decoder = JSONDecoder()
        var committed: [String: ViewerSettingsOverride] = [:]
        for record in try modelContext.fetch(FetchDescriptor<ViewerSettingsOverrideRecord>()) {
            if let layer = try? decoder.decode(ViewerSettingsOverride.self, from: record.settingsData) {
                committed[record.scopeKey] = layer
            }
        }
        let layers = ViewerSettingsLayerChanges.merged(committed: committed, uncommitted: uncommitted)
        var bookLayers: [UUID: ViewerSettingsOverride] = [:]
        var groups: [String: ViewerSettingsOverride] = [:]
        for book in books {
            bookLayers[book.bookID] = layers[ViewerSettingsScope.book(book.bookID).storageKey]
            if let key = ViewerSettingsScope.middle(seriesTitle: book.seriesTitle, folderID: book.folderID)?.storageKey {
                groups[key] = layers[key]
            }
        }
        return (bookLayers, groups)
    }

    /// Stores `data` for the scope, or removes the scope's layer when `data` is nil. Returns only
    /// once that is saved: a deleted book, or a series or folder no book uses, gets no layer back
    /// and throws `scopeUnused`, so the change stays pending until a reconcile moves or drops it.
    /// The saved row stays for that reconcile: its recorded members let it follow a rename.
    func saveViewerSettingsOverride(_ data: Data?, forKey key: String) throws {
        let existing = try modelContext.fetch(FetchDescriptor<ViewerSettingsOverrideRecord>(
            predicate: #Predicate { $0.scopeKey == key }
        ))
        var scopeGone = false
        var members: Set<UUID> = []
        switch ViewerSettingsScope(storageKey: key) {
        case let .book(id)?:
            var descriptor = FetchDescriptor<BookRecord>(predicate: #Predicate { $0.bookID == id })
            descriptor.fetchLimit = 1
            scopeGone = try modelContext.fetchCount(descriptor) == 0
        case .series?, .folder?:
            members = ViewerSettingsLayerLifecycle.members(try viewerSettingsBookPlacements())[key] ?? []
            scopeGone = members.isEmpty
        case nil:
            break
        }
        guard let data else {
            for record in existing { modelContext.delete(record) }
            if !existing.isEmpty { try save() }
            return
        }
        guard !scopeGone else { throw ViewerSettingsLayerWriteError.scopeUnused }
        let record: ViewerSettingsOverrideRecord
        if let found = existing.first {
            record = found
        } else {
            record = ViewerSettingsOverrideRecord(scopeKey: key, settingsData: data)
            modelContext.insert(record)
        }
        record.settingsData = data
        record.updatedAt = Date()
        record.memberBookIDs = members
        try save()
    }
}

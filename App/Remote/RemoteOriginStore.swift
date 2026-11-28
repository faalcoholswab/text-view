import Foundation
import OSLog
import ReaderCore
import RemoteKit

actor RemoteOriginStore {
    static let shared = RemoteOriginStore()
    private static let logger = Logger(subsystem: "com.local.textview", category: "remote-progress")

    struct Origin: Codable, Equatable, Sendable {
        let item: RemoteItem.ID
        let kind: RemoteServer.Kind
        let endpoint: URL
        var kavita: KavitaClient.ProgressContext?
        var pendingAt: Date?
        var lastPushed: RemoteProgressEcho?

        init(item: RemoteItem.ID, server: RemoteServer) {
            self.item = item
            kind = server.kind
            endpoint = server.endpoint
        }

        func matches(_ server: RemoteServer) -> Bool {
            item.serverID == server.id && kind == server.kind && endpoint == server.endpoint
        }
    }

    enum StoreError: Error {
        case unreadable
    }

    private var entries: [UUID: Origin]?
    private var unreadable = false
    /// Unreadable raw pairs preserved in native `[UUID: Origin]` wire format without a sidecar file.
    private var quarantinedPairs: [(rawKeyData: Data, uuid: UUID?, rawValueData: Data)] = []
    private var pendingVaultRemovals: Set<UUID> = []

    func origin(for id: UUID) throws -> Origin? { try load()[id] }

    func pendingIDs() throws -> [UUID] {
        try load().compactMap { $0.value.pendingAt == nil ? nil : $0.key }
    }

    func record(_ origin: Origin, for id: UUID) throws -> Bool {
        var next = try load()
        if let existing = next[id] {
            // A deduplicated import must not redirect an earlier book's sync to a different origin.
            return existing.item == origin.item && existing.kind == origin.kind && existing.endpoint == origin.endpoint
        }
        next[id] = origin
        let nextQuarantined = quarantinedPairs.filter { $0.uuid != id }
        try save(next, quarantined: nextQuarantined)
        return true
    }

    func markPending(_ date: Date, for id: UUID) throws -> Bool {
        var next = try load()
        guard let existing = next[id] else { return false }
        if let pending = existing.pendingAt, pending >= date { return true }
        next[id]?.pendingAt = date
        try save(next, quarantined: quarantinedPairs)
        return true
    }

    func clearPending(_ date: Date, for id: UUID) throws {
        var next = try load()
        guard next[id]?.pendingAt == date else { return }
        next[id]?.pendingAt = nil
        try save(next, quarantined: quarantinedPairs)
    }

    func setContext(_ value: KavitaClient.ProgressContext, for id: UUID, item: RemoteItem.ID) throws {
        var next = try load()
        guard let existing = next[id], existing.item == item, existing.kavita != value else { return }
        next[id]?.kavita = value
        try save(next, quarantined: quarantinedPairs)
    }

    func setLastPushed(_ value: RemoteProgressEcho?, for id: UUID, item: RemoteItem.ID) throws {
        var next = try load()
        guard let existing = next[id], existing.item == item, existing.lastPushed != value else { return }
        next[id]?.lastPushed = value
        try save(next, quarantined: quarantinedPairs)
    }

    func remove(_ ids: Set<UUID>) throws {
        var next = try load()
        var changed = false
        for id in ids where next.removeValue(forKey: id) != nil {
            changed = true
        }
        let nextQuarantined = quarantinedPairs.filter { pair in
            guard let parsed = pair.uuid else { return true }
            return !ids.contains(parsed)
        }
        if nextQuarantined.count != quarantinedPairs.count { changed = true }
        if changed {
            try save(next, quarantined: nextQuarantined)
        }
    }

    /// Durable cleanup journal for books moved into the vault: persisted before the catalog move
    /// commits so a crash or failed origin cleanup is retried on next launch or sync pass.
    func stageVaultRemovals(_ ids: Set<UUID>) throws {
        guard !ids.isEmpty else { return }
        var staged = try loadPendingVaultRemovals()
        let before = staged.count
        staged.formUnion(ids)
        if staged.count != before {
            try savePendingVaultRemovals(staged)
        }
    }

    func unstageVaultRemovals(_ ids: Set<UUID>) throws {
        guard !ids.isEmpty else { return }
        var staged = try loadPendingVaultRemovals()
        let before = staged.count
        staged.subtract(ids)
        guard staged.count != before else { return }
        if staged.isEmpty {
            try clearPendingVaultRemovals()
        } else {
            try savePendingVaultRemovals(staged)
        }
    }

    func pendingVaultRemovalIDs() throws -> Set<UUID> {
        try loadPendingVaultRemovals()
    }

    func completeVaultRemovals(remove removeIDs: Set<UUID>, unstage unstageIDs: Set<UUID>) throws {
        if !removeIDs.isEmpty { try remove(removeIDs) }
        try unstageVaultRemovals(removeIDs.union(unstageIDs))
    }

    private func load() throws -> [UUID: Origin] {
        if unreadable { throw StoreError.unreadable }
        if let entries { return entries }
        let loaded: [UUID: Origin]
        do {
            let url = try fileURL(create: false)
            let data = try Data(contentsOf: url)
            do {
                loaded = try JSONDecoder().decode([UUID: Origin].self, from: data)
            } catch is DecodingError {
                loaded = try salvageEntries(from: data)
            }
        } catch let error as NSError where LibraryPaths.isMissing(error) {
            loaded = [:]
        }
        entries = loaded
        return loaded
    }

    /// Recovers all valid origin records individually when a single entry fails to decode.
    /// Swift encodes `[UUID: Origin]` as an alternating `[key, value, ...]` JSON array; we also
    /// support a legacy JSON object so both layouts salvage cleanly without creating a sidecar copy.
    private func salvageEntries(from data: Data) throws -> [UUID: Origin] {
        let parsed: Any
        do {
            parsed = try JSONSerialization.jsonObject(with: data)
        } catch {
            Self.logger.error("Remote origin links file is structurally unreadable; preserving file and pausing mutations.")
            unreadable = true
            throw StoreError.unreadable
        }
        var rawPairs: [(Any, Any)] = []
        if let array = parsed as? [Any], array.count.isMultiple(of: 2) {
            var index = 0
            while index < array.count {
                rawPairs.append((array[index], array[index + 1]))
                index += 2
            }
        } else if let object = parsed as? [String: Any] {
            rawPairs = object.map { ($0.key, $0.value) }
        } else {
            Self.logger.error("Remote origin links file has unexpected JSON root; preserving file and pausing mutations.")
            unreadable = true
            throw StoreError.unreadable
        }
        let decoder = JSONDecoder()
        var recovered: [UUID: Origin] = [:]
        var quarantined: [(rawKeyData: Data, uuid: UUID?, rawValueData: Data)] = []
        for (rawKey, rawValue) in rawPairs {
            if let keyString = rawKey as? String,
               let id = UUID(uuidString: keyString),
               JSONSerialization.isValidJSONObject(rawValue),
               let itemData = try? JSONSerialization.data(withJSONObject: rawValue),
               let origin = try? decoder.decode(Origin.self, from: itemData) {
                recovered[id] = origin
            } else if let wrappedKey = try? JSONSerialization.data(withJSONObject: [rawKey]),
                      let wrappedValue = try? JSONSerialization.data(withJSONObject: [rawValue]) {
                let parsedUUID = (rawKey as? String).flatMap(UUID.init(uuidString:))
                quarantined.append((rawKeyData: wrappedKey, uuid: parsedUUID, rawValueData: wrappedValue))
            }
        }
        quarantinedPairs = quarantined
        Self.logger.error("Remote origin links partially damaged; recovered \(recovered.count, privacy: .public) entries and quarantined \(quarantined.count, privacy: .public).")
        return recovered
    }

    private func save(
        _ next: [UUID: Origin],
        quarantined nextQuarantined: [(rawKeyData: Data, uuid: UUID?, rawValueData: Data)]
    ) throws {
        guard !unreadable else { throw StoreError.unreadable }
        let payload: Data
        if nextQuarantined.isEmpty {
            payload = try JSONEncoder().encode(next)
        } else {
            let encodedValid = try JSONEncoder().encode(next)
            guard var array = try JSONSerialization.jsonObject(with: encodedValid) as? [Any] else {
                throw StoreError.unreadable
            }
            let activeIDs = Set(next.keys)
            for pair in nextQuarantined {
                if let parsed = pair.uuid, activeIDs.contains(parsed) { continue }
                if let wrappedKey = try? JSONSerialization.jsonObject(with: pair.rawKeyData) as? [Any],
                   let keyObj = wrappedKey.first,
                   let wrappedVal = try? JSONSerialization.jsonObject(with: pair.rawValueData) as? [Any],
                   let valObj = wrappedVal.first {
                    array.append(keyObj)
                    array.append(valObj)
                }
            }
            payload = try JSONSerialization.data(withJSONObject: array)
        }
        try payload.write(to: fileURL(create: true),
                          options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        entries = next
        quarantinedPairs = nextQuarantined
    }

    private func loadPendingVaultRemovals() throws -> Set<UUID> {
        if !pendingVaultRemovals.isEmpty { return pendingVaultRemovals }
        do {
            let data = try Data(contentsOf: pendingRemovalsURL(create: false))
            let decoded = try JSONDecoder().decode(Set<UUID>.self, from: data)
            pendingVaultRemovals = decoded
            return decoded
        } catch let error as NSError where LibraryPaths.isMissing(error) {
            return []
        }
    }

    private func savePendingVaultRemovals(_ ids: Set<UUID>) throws {
        try JSONEncoder().encode(ids).write(
            to: pendingRemovalsURL(create: true),
            options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication]
        )
        pendingVaultRemovals = ids
    }

    private func clearPendingVaultRemovals() throws {
        pendingVaultRemovals = []
        let url = try pendingRemovalsURL(create: false)
        do {
            try FileManager.default.removeItem(at: url)
        } catch let error as NSError where LibraryPaths.isMissing(error) {
            return
        }
    }

    private func fileURL(create: Bool) throws -> URL {
        try FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask,
                                    appropriateFor: nil, create: create)
            .appendingPathComponent("remote-origins.json")
    }

    private func pendingRemovalsURL(create: Bool) throws -> URL {
        try FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask,
                                    appropriateFor: nil, create: create)
            .appendingPathComponent("remote-origins-pending-removals.json")
    }
}

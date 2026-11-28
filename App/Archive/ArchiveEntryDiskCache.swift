#if canImport(libarchive)
import ArchiveKit
import Darwin
import Dispatch
import Foundation

/// One budget across open books. Only verified data is cached and member names
/// never participate in filesystem paths. A cache failure must not block reading.
final class ArchiveEntryDiskCache: @unchecked Sendable {
    static let shared = ArchiveEntryDiskCache()

    struct Lease: Sendable {
        fileprivate let owner: UUID
        fileprivate let epoch: UUID
    }

    struct VaultTransition: Sendable {
        fileprivate let id: UUID
    }

    private struct Item {
        let owner: UUID
        let id: ArchiveEntry.ID
        let url: URL
        let size: Int
    }

    private let disk = DispatchQueue(label: "com.local.textview.archive-entry-cache", qos: .utility)
    private let files = FileManager.default
    private let byteLimit = 128 * 1_024 * 1_024
    private var root: URL?
    private var items: [Item] = [] // Oldest first; also bounded by count.
    private var bytes = 0
    private var epoch = UUID()
    private var vaultTransitions: Set<UUID> = []
    private init() {}

    /// Capture before opening the source descriptor, not after indexing it.
    func readerLease() -> Lease? {
        disk.sync {
            guard vaultTransitions.isEmpty else { return nil }
            return Lease(owner: UUID(), epoch: epoch)
        }
    }

    /// Hold across the synchronous purge and the vault transaction; stale leases stay invalid.
    func beginVaultTransition() -> VaultTransition {
        disk.sync {
            let transition = VaultTransition(id: UUID())
            vaultTransitions.insert(transition.id)
            epoch = UUID()
            return transition
        }
    }

    func endVaultTransition(_ transition: VaultTransition) {
        disk.sync { _ = vaultTransitions.remove(transition.id) }
    }

    /// Called only on the disk queue, before even checking the cache location.
    private func isLive(_ lease: Lease) -> Bool {
        vaultTransitions.isEmpty && lease.epoch == epoch
    }

    func read(lease: Lease, id: ArchiveEntry.ID) -> Data? {
        disk.sync {
            guard isLive(lease),
                  let index = items.firstIndex(where: { $0.owner == lease.owner && $0.id == id }),
                  let root, (try? directoryExists(root)) == true else { return nil }
            let item = items[index]
            guard let handle = try? FileHandle(forReadingFrom: item.url) else {
                _ = remove(at: index)
                return nil
            }
            defer { try? handle.close() }
            guard let data = try? handle.read(upToCount: item.size + 1), data.count == item.size else {
                _ = remove(at: index)
                return nil
            }
            items.remove(at: index)
            items.append(item)
            return data
        }
    }

    func store(_ data: Data, lease: Lease, id: ArchiveEntry.ID) {
        guard !data.isEmpty, data.count <= byteLimit, !ReaderPowerPolicy.current.reduced else { return }
        disk.sync {
            guard isLive(lease),
                  !items.contains(where: { $0.owner == lease.owner && $0.id == id }),
                  let root = try? prepareDirectory() else { return }
            while data.count > byteLimit - bytes || items.count >= 512 {
                guard remove(at: 0) else { return }
            }
            let url = root.appendingPathComponent(UUID().uuidString, isDirectory: false)
            do {
                try data.write(to: url, options: [.atomic, .completeFileProtection])
                items.append(Item(owner: lease.owner, id: id, url: url, size: data.count))
                bytes += data.count
            } catch {
                try? files.removeItem(at: url)
            }
        }
    }

    func schedulePurge(lease: Lease) {
        schedulePurge(owner: lease.owner, lease: lease)
    }

    // Also used by the app to drop all entries under memory pressure.
    func schedulePurge(owner: UUID?, lease: Lease? = nil) {
        disk.async { [self] in
            guard vaultTransitions.isEmpty, lease.map(isLive) ?? true,
                  let root, (try? directoryExists(root)) == true else { return }
            for index in items.indices.reversed() where owner == nil || items[index].owner == owner {
                _ = remove(at: index)
            }
        }
    }

    /// Also clears leftovers from a previous process, even before the first cache write.
    func purgeAll() throws {
        try disk.sync {
            epoch = UUID()
            defer { resetIndex() }
            let directory = try root ?? cacheDirectory()
            try removeDirectory(directory)
        }
    }

    private func prepareDirectory() throws -> URL {
        if let root, try directoryExists(root) { return root }
        let directory = try cacheDirectory()
        // The cache is disposable; any files from a previous process are unusable.
        try removeDirectory(directory)
        resetIndex()
        try files.createDirectory(at: directory.deletingLastPathComponent(), withIntermediateDirectories: true)
        try files.createDirectory(at: directory, withIntermediateDirectories: false)
        root = directory
        return directory
    }

    private func cacheDirectory() throws -> URL {
        guard let caches = files.urls(for: .cachesDirectory, in: .userDomainMask).first else {
            throw CocoaError(.fileNoSuchFile)
        }
        // A trailing slash would make lstat dereference a symlink to a directory.
        return caches.resolvingSymlinksInPath().standardizedFileURL
            .appendingPathComponent("ArchiveEntryCache", isDirectory: false)
    }

    private func directoryExists(_ directory: URL) throws -> Bool {
        try directory.withUnsafeFileSystemRepresentation { path in
            guard let path else { throw CocoaError(.fileReadInvalidFileName) }
            var info = stat()
            guard Darwin.lstat(path, &info) == 0 else {
                let code = errno
                if code == ENOENT { return false }
                throw NSError(domain: NSPOSIXErrorDomain, code: Int(code))
            }
            // Reject a symlink (even a dangling one) or any other non-directory.
            guard info.st_mode & mode_t(Darwin.S_IFMT) == mode_t(Darwin.S_IFDIR) else {
                throw CocoaError(.fileWriteNoPermission)
            }
            return true
        }
    }

    private func removeDirectory(_ directory: URL) throws {
        guard try directoryExists(directory) else { return }
        guard directory.resolvingSymlinksInPath().path == directory.path else {
            throw CocoaError(.fileWriteNoPermission)
        }
        try files.removeItem(at: directory)
    }

    private func resetIndex() {
        root = nil
        items.removeAll()
        bytes = 0
    }

    @discardableResult private func remove(at index: Int) -> Bool {
        let item = items[index]
        do { try files.removeItem(at: item.url) }
        catch let error as CocoaError where error.code == .fileNoSuchFile { }
        catch { return false }
        items.remove(at: index)
        bytes -= item.size
        return true
    }
}
#endif

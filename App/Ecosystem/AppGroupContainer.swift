import Foundation
import ReaderCore

@MainActor
enum AppGroupContainer {
    nonisolated static let url = FileManager.default.containerURL(
        forSecurityApplicationGroupIdentifier: SharedEcosystemStore.appGroupIdentifier
    )

    private static let inbox = InboxStorage()

    struct Delivery: Sendable {
        let manifest: SharedInboxManifest
        let file: URL
        fileprivate let slot: URL
    }

    struct InboxScan: Sendable {
        var staged: [(delivery: Delivery, file: DeliveredFile)] = []
        var paused = Set<UUID>()
    }

    static func scanInbox(excluding inFlight: Set<UUID>, attempted: Set<UUID>, includePaused: Bool) async -> InboxScan {
        await inbox.scan(excluding: inFlight, attempted: attempted, includePaused: includePaused)
    }

    static func discardStagedInboxFiles(_ scan: InboxScan) async { await inbox.discardStaged(scan) }

    static func discardPausedInboxDeliveries(excluding inFlight: Set<UUID>) async -> (success: Bool, paused: Set<UUID>) {
        await inbox.discardPaused(excluding: inFlight)
    }

    static func recordWebLinkOrigin(_ delivery: Delivery, outcome: FileImportService.Outcome) {
        guard delivery.manifest.kind == .webURL, outcome.book.format == .html, !outcome.reused,
              let digest = outcome.book.contentSHA256 else { return }
        SharedWebLinkOriginStore.record(outcome.book.id, sha256: digest)
    }

    static func finishInboxDelivery(
        _ delivery: Delivery, file: DeliveredFile, error: Error?
    ) async -> (message: String?, paused: Set<UUID>) {
        let code = error.map { ($0 as? FileImportError)?.errorCode ?? .unknown }
        return await inbox.finish(delivery, file: file, disposition: SharedInboxDisposition(sharedErrorCode: code))
    }

    private actor InboxStorage {
        private var unpersistedRetryCounts: [UUID: UInt8] = [:]

        func scan(excluding inFlight: Set<UUID>, attempted: Set<UUID>, includePaused: Bool) -> InboxScan {
            var result = InboxScan()
            for delivery in slots() {
                guard !Task.isCancelled else { break }
                let id = delivery.manifest.id
                let automatic = retryBudget(for: delivery).canRetryAutomatically
                if !automatic { result.paused.insert(id) }
                guard !inFlight.contains(id) else { continue }
                guard automatic ? !attempted.contains(id) : includePaused else { continue }
                let file = delivery.file
                guard SharedInboxFormat.isRealDirectory(file.deletingLastPathComponent()),
                      let size = SharedInboxFormat.regularFileSize(at: file),
                      (1...SharedInboxFormat.maximumFileBytes).contains(size),
                      let staged = FileImportService.stageDeliveries([file], origin: .openURL).first else { continue }
                result.staged.append((delivery, staged))
            }
            return result
        }

        func discardStaged(_ scan: InboxScan) {
            for delivery in scan.staged { FileImportService.discardDelivery(delivery.file) }
        }

        func discardPaused(excluding inFlight: Set<UUID>) -> (Bool, Set<UUID>) {
            var success = true
            for delivery in slots() where !inFlight.contains(delivery.manifest.id) {
                let id = delivery.manifest.id
                guard manifest(in: delivery.slot)?.id == id, !retryBudget(for: delivery).canRetryAutomatically else { continue }
                do {
                    try FileManager.default.removeItem(at: delivery.slot)
                    unpersistedRetryCounts[id] = nil
                } catch {
                    success = false
                }
            }
            return (success, pausedIDs())
        }

        func finish(_ delivery: Delivery, file: DeliveredFile, disposition: SharedInboxDisposition) -> (String?, Set<UUID>) {
            FileImportService.discardDelivery(file)
            let id = delivery.manifest.id
            guard manifest(in: delivery.slot)?.id == id else { return (nil, pausedIDs()) }
            if disposition == .remove {
                try? FileManager.default.removeItem(at: delivery.slot)
                unpersistedRetryCounts[id] = nil
                return (nil, pausedIDs())
            }
            var budget = retryBudget(for: delivery)
            budget.recordRetryableFailure()
            do {
                try Data([budget.failures]).write(to: retryFile(in: delivery.slot), options: .atomic)
                unpersistedRetryCounts[id] = nil
            } catch {
                unpersistedRetryCounts[id] = budget.failures
            }
            let message = budget.canRetryAutomatically
                ? String(localized: "공유 파일은 보관했어요. 다음에 앱을 열면 다시 시도해요.")
                : String(localized: "공유 파일은 보관했어요. ‘파일 가져오기’에서 다시 시도하거나 삭제할 수 있어요.")
            return (message, pausedIDs())
        }

        private func slots() -> [Delivery] {
            guard let inbox = AppGroupContainer.url?.appendingPathComponent(SharedInboxFormat.directoryName, isDirectory: true),
                  SharedInboxFormat.isRealDirectory(inbox) else { return [] }
            return (0..<SharedInboxFormat.maximumItems).compactMap { index in
                let slot = SharedInboxFormat.slot(index, in: inbox)
                guard let item = manifest(in: slot) else { return nil }
                let file = SharedInboxFormat.payload(for: item, in: slot)
                return Delivery(manifest: item, file: file, slot: slot)
            }.sorted { $0.manifest.stagedAt < $1.manifest.stagedAt }
        }

        private func pausedIDs() -> Set<UUID> {
            Set(slots().lazy.filter { !self.retryBudget(for: $0).canRetryAutomatically }.map(\.manifest.id))
        }

        private func retryBudget(for delivery: Delivery) -> SharedInboxRetryBudget {
            let persisted = SharedEcosystemStore.readRegularFile(retryFile(in: delivery.slot), maximumBytes: 1)?.first ?? 0
            return SharedInboxRetryBudget(failures: max(persisted, unpersistedRetryCounts[delivery.manifest.id] ?? 0))
        }

        private func retryFile(in slot: URL) -> URL { slot.appendingPathComponent("retry-count") }

        private func manifest(in slot: URL) -> SharedInboxManifest? {
            guard SharedInboxFormat.isRealDirectory(slot), let data = SharedEcosystemStore.readRegularFile(
                slot.appendingPathComponent(SharedInboxFormat.manifestFileName), maximumBytes: SharedInboxFormat.maximumManifestBytes
            ) else { return nil }
            return try? SharedInboxFormat.decode(data)
        }
    }
}

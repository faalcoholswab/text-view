import DesignSystem
import Foundation
import ReaderCore
import SwiftUI

@MainActor
struct SampleBooksInstallButton: View {
    let library: LibrarySession
    @Environment(PrivacyLockManager.self) private var privacyLock: PrivacyLockManager?
    @Environment(\.scenePhase) private var scenePhase
    @State private var request: UUID?
    @State private var feedback: Feedback?

    private enum Feedback {
        case summary(SampleBooksInstaller.Summary)
        case failed
    }

    private var canInstall: Bool { library.canWrite && privacyLock?.isLocked == false && scenePhase == .active }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Button {
                guard canInstall, request == nil else { return }
                feedback = nil
                request = UUID()
            } label: {
                Label {
                    Text("샘플 도서 추가")
                } icon: {
                    Image(systemName: "book.closed").accessibilityHidden(true)
                }
                .frame(maxWidth: .infinity, minHeight: ReadingSpacing.minTouchTarget, alignment: .leading)
            }
            .disabled(!canInstall || request != nil)
            if request != nil {
                ProgressView("샘플 도서를 추가하는 중…")
            } else if let feedback {
                resultText(feedback)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
        }
        .task(id: canInstall ? request : nil) { [installation = canInstall ? request : nil] in
            guard let request = installation, self.request == request, canInstall else { return }
            defer { if self.request == request { self.request = nil } }
            do {
                let summary = try await SampleBooksInstaller.install(in: library) { canInstall }
                if !Task.isCancelled, canInstall { feedback = .summary(summary) }
            } catch is CancellationError {
                return
            } catch {
                if !Task.isCancelled, canInstall { feedback = .failed }
            }
        }
    }

    private func resultText(_ feedback: Feedback) -> Text {
        switch feedback {
        case let .summary(summary) where summary.failed == 0 && summary.added == 0:
            Text("모든 샘플 도서가 이미 서재에 있어요.")
        case let .summary(summary) where summary.failed == 0:
            Text("샘플 도서 \(summary.added)권을 추가했어요.")
        case let .summary(summary) where summary.added > 0:
            Text("샘플 도서 \(summary.added)권을 추가했지만 \(summary.failed)권을 추가하지 못했어요. 다시 시도해 주세요.")
        default:
            Text("샘플 도서를 추가하지 못했어요. 다시 시도해 주세요.")
        }
    }
}

@MainActor
private enum SampleBooksInstaller {
    struct Summary {
        var added = 0
        var failed = 0
    }

    static func install(in library: LibrarySession, isAllowed: () -> Bool) async throws -> Summary {
        let store = try await library.store()
        try Task.checkCancellation()
        guard isAllowed() else { throw CancellationError() }
        let manager = FileManager.default
        let folder = manager.temporaryDirectory.appendingPathComponent("TextViewSamples-\(UUID().uuidString)", isDirectory: true)
        try manager.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? manager.removeItem(at: folder) }
        var summary = Summary()
        // A canceled or partially successful install can still have committed an earlier book.
        defer { library.refreshCatalog() }
        for sample in BuiltInSampleBooks.generate() {
            try Task.checkCancellation()
            guard isAllowed() else { throw CancellationError() }
            do {
                let url = folder.appendingPathComponent(sample.filename)
                try sample.data.write(to: url)
                for delivery in FileImportService.stageDeliveries([url], origin: .picker, mode: .copied) {
                    defer { FileImportService.discardDelivery(delivery) }
                    let outcome = try await FileImportService.importDelivered(delivery, into: store)
                    if !outcome.reused { summary.added += 1 }
                }
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                summary.failed += 1
            }
        }
        return summary
    }
}

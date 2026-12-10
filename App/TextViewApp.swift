import ArchiveKit
import Combine
import Foundation
import SwiftUI
import UIKit

@main
@MainActor
struct TextViewApp: App {
    @State private var library = LibrarySession()
    @State private var remoteServers = RemoteServerStore()
    @State private var privacyLock = PrivacyLockManager()
    @State private var readingStats = ReadingStatsStore()
    @State private var didCleanRemoteLeftovers = false
    @State private var incoming = IncomingDocuments()
    @State private var cloudSync = CloudSyncCoordinator()
    @State private var proAccess = ProAccessStore()
    private let settings = ViewerSettingsStore()
    private let processStart = Date()

    init() {
        AppGroupContainer.prepareSnapshot()
        _ = ReaderDailyMetrics.shared
        _ = ReaderPowerPolicy.shared
        #if canImport(libarchive)
        ArchiveCodecRegistry.shared.register(LibArchiveCodecProvider())
        #endif
    }

    var body: some Scene {
        WindowGroup {
            PrivacyLockSceneRoot(privacyLock: privacyLock) {
                root.task {
                    if !didCleanRemoteLeftovers {
                        didCleanRemoteLeftovers = true
                        let processStart = self.processStart
                        Task.detached(priority: .utility) {
                            RemoteImportService.removeLeftovers()
                            TextViewerViewModel.removeSnapshotLeftovers()
                            FileImportService.removeDeliveryLeftovers()
                            BackupWorkspace.removeLeftovers(createdBefore: processStart)
                            AnnotationExport.removeLeftovers(createdBefore: processStart)
                        }
                    }
                    library.attachPersistence(settings: settings, readingStats: readingStats)
                    await library.openIfNeeded()
                    cloudSync.attach(library: library, settings: settings, readingStats: readingStats, incoming: incoming)
                }
            }
            .environment(privacyLock)
            .environment(cloudSync)
            .environment(proAccess)
            .readerRemoteHosting(privacyLock: privacyLock, proAccess: proAccess)
            .appAppearance()
            .task {
                proAccess.attach(privacyLock: privacyLock)
                proAccess.start()
            }
            .task { await UserFontManager.shared.registerSavedFonts(clearingIn: settings) }
            .onReceive(NotificationCenter.default.publisher(for: UIApplication.willEnterForegroundNotification)) { _ in
                proAccess.refresh()
            }
            // SwiftUI drops URLs without a mounted handler; the root tab mounts only after unlock.
            .onOpenURL { incoming.receive($0) }
            .librarySpotlight(library: library, privacyLock: privacyLock)
            .onReceive(NotificationCenter.default.publisher(for: UIApplication.protectedDataDidBecomeAvailableNotification)) { _ in
                privacyLock.retryStorage()
                library.attachPersistence(settings: settings, readingStats: readingStats)
                if library.status.failure != nil {
                    Task { await library.retryOpen() }
                } else if library.backupPublicationRecoveryPending || library.inventory.unfinishedImports {
                    Task { await library.refreshInventory() }
                }
                if library.backupPreferencesPending {
                    Task { await library.retryPendingBackupPreferences() }
                }
            }
            .onReceive(NotificationCenter.default.publisher(for: UIApplication.didReceiveMemoryWarningNotification)) { _ in
                TextViewerViewModel.cache.removeAll()
                TextViewerViewModel.offsetCache.removeAll()
                ComicPageCache.shared.removeBitmaps()
                CoverStore.clearMemoryCache()
                #if canImport(libarchive)
                ArchiveEntryDiskCache.shared.schedulePurge(owner: nil)
                #endif
            }
        }
    }

    private var root: some View {
        RootTabView(
            library: library, settings: settings, remoteServers: remoteServers,
            incoming: incoming, readingStats: readingStats
        )
    }
}

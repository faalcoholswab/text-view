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

    init() {
        AppGroupContainer.prepareSnapshot()
        _ = ReaderDailyMetrics.shared
        // Start observing thermal and power changes before any reader or decode queue reads the policy.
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
                        Task.detached(priority: .utility) {
                            RemoteImportService.removeLeftovers()
                            TextViewerViewModel.removeSnapshotLeftovers()
                            FileImportService.removeDeliveryLeftovers()
                        }
                    }
                    library.attachPersistence(settings: settings, readingStats: readingStats)
                    await library.openIfNeeded()
                    // The probe runs first; CloudKit is never touched without the iCloud entitlement.
                    cloudSync.attach(library: library, settings: settings, readingStats: readingStats, incoming: incoming)
                }
            }
            .environment(privacyLock)
            .environment(cloudSync)
            .environment(proAccess)
            .readerRemoteHosting(privacyLock: privacyLock, proAccess: proAccess)
            .appAppearance()
            // Outside the privacy lock: the probe and the Transaction.updates listener start at launch
            // even while the library is locked. Nothing is presented from here; purchase notices
            // wait for the lock to open.
            .task {
                proAccess.attach(privacyLock: privacyLock)
                proAccess.start()
            }
            .task { await UserFontManager.shared.registerSavedFonts(clearingIn: settings) }
            .onReceive(NotificationCenter.default.publisher(for: UIApplication.willEnterForegroundNotification)) { _ in
                proAccess.refresh()
            }
            // Here, not on RootTabView: the privacy lock keeps that view unmounted until the first
            // unlock, and SwiftUI drops a URL that arrives while no onOpenURL handler is mounted.
            // The file is staged synchronously, before the delivered URL can disappear.
            .onOpenURL { incoming.receive($0) }
            .librarySpotlight(library: library, privacyLock: privacyLock)
            .onReceive(NotificationCenter.default.publisher(for: UIApplication.protectedDataDidBecomeAvailableNotification)) { _ in
                privacyLock.retryStorage()
                library.attachPersistence(settings: settings, readingStats: readingStats)
                if library.status == .unavailable {
                    Task { await library.retryOpen() }
                } else if library.backupPublicationRecoveryPending {
                    Task { await library.retryBackupPublicationRecovery() }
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

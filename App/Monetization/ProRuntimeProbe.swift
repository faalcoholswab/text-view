import Darwin
import Foundation
import MachO
import MonetizationKit
import ReaderCore
import StoreKit

/// Decides whether StoreKit governs Pro access in this process (`RuntimeModeResolver` holds the
/// contract). It reads the same evidence as `CloudSyncEntitlementProbe`: the running main image
/// against the bundle executable (hosted containers such as LiveContainer), the executable's code
/// signature via `CloudSyncCodeSignature` (unsigned, ad-hoc or linker-signed), its application and
/// team identifiers and `get-task-allow`, and whether `embedded.mobileprovision` exists
/// (development, Ad-Hoc, Enterprise and free-account installs carry one; App Store and TestFlight
/// builds never do). Only then does a verified `AppTransaction` decide.
enum ProRuntimeProbe {
    #if DEBUG
    /// Xcode StoreKit testing (`Configuration/TextView.storekit`) runs development-signed or in the
    /// simulator, which is sideload by contract; this launch argument opts a Debug build into
    /// enforcement. Release builds (every CI and distributed IPA) do not contain it.
    static let storeKitTestingArgument = "-TextViewStoreKitTesting"
    #endif

    /// File I/O runs off the main thread. The app transaction is read only when the signature
    /// already looks like an App Store / TestFlight build.
    static func detect() async -> RuntimeMode {
        #if DEBUG
        if ProcessInfo.processInfo.arguments.contains(storeKitTestingArgument) { return .enforced }
        #endif
        return await resolveInstall { await sharedAppTransaction() }
    }

    /// Only call from a user action: refreshing can prompt for App Store authentication.
    static func verifyStoreInstall() async throws -> RuntimeMode {
        try await resolveInstall { evidence(try await AppTransaction.refresh()) }
    }

    private static func resolveInstall(
        _ read: @Sendable () async throws -> AppTransactionEvidence
    ) async rethrows -> RuntimeMode {
        var observed = await Task.detached(priority: .userInitiated) { facts() }.value
        if RuntimeModeResolver.signatureVerdict(observed) == nil {
            observed.appTransaction = try await read()
        }
        return RuntimeModeResolver.resolve(observed)
    }

    /// `AppTransaction.shared`, the App Store's signed record that this install came from the App
    /// Store or TestFlight. Nothing is remembered: when it cannot be read (offline, App Store
    /// unreachable) the answer is `.unavailable`, and `ProAccessStore` probes again on the next
    /// foreground or launch.
    private static func sharedAppTransaction() async -> AppTransactionEvidence {
        do {
            return evidence(try await AppTransaction.shared)
        } catch {
            return .unavailable
        }
    }

    private static func evidence(_ result: VerificationResult<AppTransaction>) -> AppTransactionEvidence {
        switch result {
        case let .verified(transaction):
            return .verified(environment: environment(transaction.environment), bundleID: transaction.bundleID)
        case .unverified:
            return .unverified
        }
    }

    private static func environment(_ environment: AppStore.Environment) -> AppTransactionEvidence.Environment {
        if environment == .production { return .production }
        if environment == .sandbox { return .sandbox }
        if environment == .xcode { return .xcode }
        return .other
    }

    private static func facts() -> RuntimeSignatureFacts {
        let bundleID = Bundle.main.bundleIdentifier
        let hasProfile = Bundle.main.url(forResource: "embedded", withExtension: "mobileprovision") != nil
        func make(hosted: Bool, _ signature: RuntimeSignatureFacts.Signature) -> RuntimeSignatureFacts {
            #if targetEnvironment(simulator)
            let simulator = true
            #else
            let simulator = false
            #endif
            return RuntimeSignatureFacts(
                isSimulator: simulator, isHostedProcess: hosted, signature: signature, bundleIdentifier: bundleID,
                hasEmbeddedProvisioningProfile: hasProfile
            )
        }
        guard let executable = Bundle.main.executableURL, let running = MainImage.current() else {
            return make(hosted: false, .unreadable)
        }
        // A host loads this app's binary into its own process, whose entitlements are the host's.
        guard let bundlePath = canonicalPath(executable.path), bundlePath == canonicalPath(running.path) else {
            return make(hosted: true, .unreadable)
        }
        guard let data = try? Data(contentsOf: executable, options: .alwaysMapped) else {
            return make(hosted: false, .unreadable)
        }
        switch CloudSyncCodeSignature.entitlements(executable: data, cpuType: running.cpuType, cpuSubtype: running.cpuSubtype) {
        case let .success(entitlements):
            // Parsing succeeded only proves a non-ad-hoc signature; the resolver also requires
            // no get-task-allow and an exact <TeamID>.<bundle ID>, then a verified app transaction.
            return make(hosted: false, .distribution(RuntimeSignatureFacts.DistributionEntitlements(
                applicationIdentifier: entitlements.applicationIdentifier, teamIdentifier: entitlements.teamIdentifier,
                getTaskAllow: entitlements.getTaskAllow ?? false
            )))
        case .failure(.unsigned):
            return make(hosted: false, .unsigned)
        case .failure(.adHocSignature):
            return make(hosted: false, .adHocOrLinker)
        case .failure(.noMatchingSlice):
            return make(hosted: false, .foreignSlice)
        case .failure:
            return make(hosted: false, .unreadable)
        }
    }

    private static func canonicalPath(_ path: String) -> String? {
        guard let resolved = realpath(path, nil) else { return nil }
        defer { free(resolved) }
        return String(cString: resolved)
    }
}

/// The process's main image as dyld loaded it (image 0): its path and the running CPU slice.
private struct MainImage {
    let path: String
    let cpuType: Int32
    let cpuSubtype: Int32

    static func current() -> MainImage? {
        guard _dyld_image_count() > 0, let header = _dyld_get_image_header(0), let name = _dyld_get_image_name(0) else {
            return nil
        }
        return MainImage(path: String(cString: name), cpuType: header.pointee.cputype, cpuSubtype: header.pointee.cpusubtype)
    }
}

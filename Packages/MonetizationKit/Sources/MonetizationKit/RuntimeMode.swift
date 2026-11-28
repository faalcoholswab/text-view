import Foundation

/// Whether StoreKit decides Pro access for this process.
public enum RuntimeMode: Sendable, Hashable, Codable {
    /// The launch probe has not answered yet.
    case undetermined
    /// An App Store / TestFlight build: StoreKit entitlements decide.
    case enforced
    /// A signature-level sideload is unlocked. Legacy app-transaction reasons retain this
    /// Codable representation but mean a store install is not yet confirmed.
    case sideload(SideloadReason)

    public var isEnforced: Bool { self == .enforced }

    public var isSideload: Bool {
        if case .sideload = self { return !isStoreUnconfirmed }
        return false
    }

    public var isStoreUnconfirmed: Bool {
        switch self {
        case .sideload(.appTransactionUnverified), .sideload(.appTransactionMismatch),
             .sideload(.appTransactionUnavailable):
            return true
        default:
            return false
        }
    }

    /// Presentation only: don't promote membership before the probe resolves, or on a
    /// signature-level sideload. App transaction failures can be genuine Store installs.
    public func showsProUI(isFreePreviewEnabled: Bool) -> Bool {
        isEnforced || isStoreUnconfirmed || (self == .sideload(.unsigned) && isFreePreviewEnabled)
    }
}

public enum SideloadReason: String, Sendable, Hashable, Codable {
    case simulator
    /// Loaded into another app's process (LiveContainer and similar hosts).
    case hostedContainer
    /// No code signature at all (the unsigned CI IPA before re-signing).
    case unsigned
    /// Ad-hoc or linker-signed.
    case adHocSigned
    /// Not signed exactly as `<TeamID>.<bundle ID>` (a different app, a wildcard, or no team).
    case applicationIdentifierMismatch
    /// `get-task-allow`: development signing (debuggable); App Store / TestFlight builds never have it.
    case debuggable
    /// Carries `embedded.mobileprovision`: development, Ad-Hoc, Enterprise or free-account signing.
    /// App Store and TestFlight builds never carry one.
    case provisioningProfilePresent
    /// The executable or its signature could not be read or parsed.
    case unreadableSignature
    /// The App Store's signed app transaction failed verification.
    case appTransactionUnverified
    /// The app transaction is for another app, or from an environment that is not the App Store
    /// or TestFlight.
    case appTransactionMismatch
    /// No app transaction could be read, and none was verified for this build before.
    case appTransactionUnavailable
}

/// The App Store's `AppTransaction` for this install, as plain values.
public enum AppTransactionEvidence: Sendable, Hashable {
    public enum Environment: String, Sendable, Hashable, Codable {
        case production
        /// TestFlight (and sandbox) installs.
        case sandbox
        case xcode
        case other
    }

    /// Not read (the signature already decided).
    case notChecked
    /// `VerificationResult.verified`, or the same verified answer remembered for this exact build
    /// when the App Store cannot be reached.
    case verified(environment: Environment, bundleID: String)
    case unverified
    case unavailable
}

/// What the app could observe about its own signature, gathered off the main thread.
public struct RuntimeSignatureFacts: Sendable, Hashable {
    /// The entitlements of a distribution-looking (neither ad-hoc nor linker-signed) signature.
    public struct DistributionEntitlements: Sendable, Hashable {
        public var applicationIdentifier: String?
        public var teamIdentifier: String?
        public var getTaskAllow: Bool

        public init(applicationIdentifier: String?, teamIdentifier: String?, getTaskAllow: Bool) {
            self.applicationIdentifier = applicationIdentifier
            self.teamIdentifier = teamIdentifier
            self.getTaskAllow = getTaskAllow
        }
    }

    public enum Signature: Sendable, Hashable {
        /// Neither ad-hoc nor linker-signed, with the entitlements it carries.
        case distribution(DistributionEntitlements)
        case adHocOrLinker
        case unsigned
        /// No slice for the running CPU: the binary on disk is not the one running.
        case foreignSlice
        case unreadable
    }

    public var isSimulator: Bool
    /// The running main image is not this bundle's executable.
    public var isHostedProcess: Bool
    public var signature: Signature
    public var bundleIdentifier: String?
    public var hasEmbeddedProvisioningProfile: Bool
    public var appTransaction: AppTransactionEvidence

    public init(
        isSimulator: Bool, isHostedProcess: Bool, signature: Signature, bundleIdentifier: String?,
        hasEmbeddedProvisioningProfile: Bool, appTransaction: AppTransactionEvidence = .notChecked
    ) {
        self.isSimulator = isSimulator
        self.isHostedProcess = isHostedProcess
        self.signature = signature
        self.bundleIdentifier = bundleIdentifier
        self.hasEmbeddedProvisioningProfile = hasEmbeddedProvisioningProfile
        self.appTransaction = appTransaction
    }
}

public enum RuntimeModeResolver {
    /// Why the signature alone already rules out enforcement, or nil when it looks like an App
    /// Store / TestFlight build: the process is its own bundle's executable, distribution-signed,
    /// not debuggable, signed exactly for `<TeamID>.<bundle ID>`, with no provisioning profile.
    /// Only then is the app transaction worth reading.
    public static func signatureVerdict(_ facts: RuntimeSignatureFacts) -> SideloadReason? {
        if facts.isSimulator { return .simulator }
        if facts.isHostedProcess { return .hostedContainer }
        switch facts.signature {
        case .unsigned: return .unsigned
        case .adHocOrLinker: return .adHocSigned
        case .foreignSlice: return .hostedContainer
        case .unreadable: return .unreadableSignature
        case let .distribution(entitlements):
            guard let applicationIdentifier = entitlements.applicationIdentifier,
                  let teamIdentifier = entitlements.teamIdentifier, let bundleID = facts.bundleIdentifier,
                  applicationIdentifierMatches(applicationIdentifier, teamIdentifier: teamIdentifier, bundleID: bundleID) else {
                return .applicationIdentifierMismatch
            }
            if entitlements.getTaskAllow { return .debuggable }
            if facts.hasEmbeddedProvisioningProfile { return .provisioningProfilePresent }
            return nil
        }
    }

    /// StoreKit is enforced only with positive evidence: an App-Store-style signature and a
    /// verified app transaction for this bundle from the App Store or TestFlight. An ambiguous
    /// app transaction leaves the store install unconfirmed, not eligible for the sideload unlock.
    public static func resolve(_ facts: RuntimeSignatureFacts) -> RuntimeMode {
        if let reason = signatureVerdict(facts) { return .sideload(reason) }
        switch facts.appTransaction {
        case let .verified(environment, bundleID):
            guard bundleID == facts.bundleIdentifier, environment == .production || environment == .sandbox else {
                return .sideload(.appTransactionMismatch)
            }
            return .enforced
        case .unverified:
            return .sideload(.appTransactionUnverified)
        case .unavailable, .notChecked:
            return .sideload(.appTransactionUnavailable)
        }
    }

    /// Exactly `<TeamID>.<bundle ID>`; wildcards and other prefixes never match.
    public static func applicationIdentifierMatches(
        _ applicationIdentifier: String, teamIdentifier: String, bundleID: String
    ) -> Bool {
        guard !teamIdentifier.isEmpty, !bundleID.isEmpty, !teamIdentifier.contains("."),
              !applicationIdentifier.contains("*") else { return false }
        return applicationIdentifier == "\(teamIdentifier).\(bundleID)"
    }
}

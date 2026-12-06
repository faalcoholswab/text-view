import Foundation

public enum RuntimeMode: Sendable, Hashable, Codable {
    case undetermined
    case enforced
    // Old app-transaction reasons keep this Codable case but do not unlock sideload access.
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

    public func showsProUI(isFreePreviewEnabled: Bool) -> Bool {
        isEnforced || isStoreUnconfirmed || (self == .sideload(.unsigned) && isFreePreviewEnabled)
    }
}

public enum SideloadReason: String, Sendable, Hashable, Codable {
    case simulator
    // A host such as LiveContainer can run a different app's executable.
    case hostedContainer
    case unsigned
    case adHocSigned
    case applicationIdentifierMismatch
    // App Store and TestFlight signing omit `get-task-allow`.
    case debuggable
    // App Store and TestFlight builds do not carry `embedded.mobileprovision`.
    case provisioningProfilePresent
    case unreadableSignature
    case appTransactionUnverified
    case appTransactionMismatch
    case appTransactionUnavailable
}

public enum AppTransactionEvidence: Sendable, Hashable {
    public enum Environment: String, Sendable, Hashable, Codable {
        case production
        // StoreKit reports TestFlight through the sandbox environment.
        case sandbox
        case xcode
        case other
    }

    case notChecked
    // An offline fallback may reuse verification only for the exact same build.
    case verified(environment: Environment, bundleID: String)
    case unverified
    case unavailable
}

public struct RuntimeSignatureFacts: Sendable, Hashable {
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
        case distribution(DistributionEntitlements)
        case adHocOrLinker
        case unsigned
        // A missing slice for the running CPU means the disk binary is not the running one.
        case foreignSlice
        case unreadable
    }

    public var isSimulator: Bool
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

    public static func applicationIdentifierMatches(
        _ applicationIdentifier: String, teamIdentifier: String, bundleID: String
    ) -> Bool {
        guard !teamIdentifier.isEmpty, !bundleID.isEmpty, !teamIdentifier.contains("."),
              !applicationIdentifier.contains("*") else { return false }
        return applicationIdentifier == "\(teamIdentifier).\(bundleID)"
    }
}

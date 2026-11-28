import CloudKit
import Darwin
import Foundation
import MachO
import ReaderCore

/// What the running build may do with iCloud, for the verified account.
struct CloudSyncCapabilities: Equatable, Sendable {
    let containerIdentifier: String
    /// `CKCurrentUserDefaultName` record name: the account persisted sync state belongs to.
    let accountRecordName: String
    /// The archived `ubiquityIdentityToken` when iCloud Drive (the ubiquity container) is usable;
    /// book-file work is bound to it.
    let ubiquityToken: Data?

    var supportsDrive: Bool { ubiquityToken != nil }
}

/// Result of `CloudSyncEntitlementProbe`; only `.available` allows creating the sync engine.
enum CloudSyncAvailability: Equatable, Sendable {
    case checking
    /// No usable distribution signature (CI build, ad-hoc or self-signed sideload, simulator).
    case unsignedBuild
    /// Running inside another app's process (LiveContainer and similar hosts).
    case hostedContainer
    /// Signed, but without the iCloud (CloudKit) capability for this app's container.
    case missingEntitlement
    /// Signed with CloudKit but without push notifications, which `CKSyncEngine` requires.
    case missingPushEntitlement
    case notSignedIn
    case restricted
    case temporarilyUnavailable
    case couldNotDetermine
    case available(CloudSyncCapabilities)

    var isAvailable: Bool { capabilities != nil }

    var capabilities: CloudSyncCapabilities? {
        if case let .available(capabilities) = self { return capabilities }
        return nil
    }

    var badgeTitle: String {
        switch self {
        case .checking: return String(localized: "확인 중")
        case .unsignedBuild: return String(localized: "이 설치 방식에서는 사용할 수 없음")
        case .hostedContainer: return String(localized: "다른 앱 안에서 실행 중")
        case .missingEntitlement: return String(localized: "iCloud 권한 없음")
        case .missingPushEntitlement: return String(localized: "푸시 알림 권한 없음")
        case .notSignedIn: return String(localized: "iCloud에 로그인되지 않음")
        case .restricted: return String(localized: "iCloud 사용이 제한됨")
        case .temporarilyUnavailable: return String(localized: "iCloud를 잠시 사용할 수 없음")
        case .couldNotDetermine: return String(localized: "iCloud 상태를 확인하지 못함")
        case .available: return String(localized: "사용 가능")
        }
    }

    var explanation: String {
        switch self {
        case .checking:
            return String(localized: "iCloud를 사용할 수 있는지 확인하고 있어요.")
        case .unsignedBuild:
            return String(localized: "서명되지 않았거나 iCloud 권한 없이 설치된 앱이에요. iCloud 동기화는 개발자 계정으로 iCloud 기능을 켜고 서명한 빌드에서만 쓸 수 있어요. 서재와 읽기 기록은 이 기기에 그대로 안전하게 저장돼요.")
        case .hostedContainer:
            return String(localized: "LiveContainer 같은 다른 앱 안에서 실행 중이라 iCloud를 쓸 수 없어요. 그 밖의 기능은 평소처럼 쓸 수 있고, 데이터는 이 기기에 저장돼요.")
        case .missingEntitlement:
            return String(localized: "이 빌드에는 Text View용 iCloud 컨테이너 권한이 없어요. iCloud(CloudKit) 기능을 켠 프로비저닝 프로파일로 다시 서명하면 동기화를 켤 수 있어요.")
        case .missingPushEntitlement:
            return String(localized: "iCloud 동기화는 변경 사항을 받기 위해 푸시 알림 기능이 필요해요. 푸시 알림(aps-environment) 권한을 포함한 프로비저닝 프로파일로 다시 서명해 주세요.")
        case .notSignedIn:
            return String(localized: "이 기기에서 iCloud에 로그인되어 있지 않아요. 설정 앱 > [사용자 이름]에서 로그인한 뒤 다시 확인해 주세요.")
        case .restricted:
            return String(localized: "자녀 보호 기능이나 기기 관리 설정 때문에 iCloud를 쓸 수 없어요.")
        case .temporarilyUnavailable:
            return String(localized: "iCloud 계정을 잠시 사용할 수 없어요. 설정 앱에서 Apple 계정 상태를 확인한 뒤 다시 시도해 주세요.")
        case .couldNotDetermine:
            return String(localized: "iCloud 계정 상태를 확인하지 못했어요. 네트워크 연결을 확인하고 다시 시도해 주세요.")
        case let .available(capabilities):
            return capabilities.supportsDrive
                ? String(localized: "책 정보, 읽은 위치, 책갈피, 주석, 폴더·태그·모음, 읽기 기록과 보기 설정을 iCloud로 동기화할 수 있어요. 비밀 서재의 책은 동기화하지 않아요.")
                : String(localized: "책 정보와 읽기 기록은 동기화할 수 있지만, iCloud Drive가 꺼져 있거나 컨테이너를 찾지 못해 책 파일 동기화는 쓸 수 없어요. 비밀 서재의 책은 동기화하지 않아요.")
        }
    }
}

/// Decides whether CloudKit may be touched. `CKContainer(identifier:)` raises an Objective-C
/// exception (an uncatchable crash) in a process without the iCloud entitlement, which is the
/// normal case for the unsigned CI build and inside LiveContainer. So, in order:
///
/// 1. Plain file and process inspection: the running image must be this bundle's executable,
///    distribution-signed (not ad-hoc) with DER entitlements granting CloudKit for the container
///    and `aps-environment`; an embedded provisioning profile, when present, must agree.
/// 2. Only then a `CKContainer` and `accountStatus()`, the supported signed-in preflight.
/// 3. Only for `.available`: the account's user record (binds persisted state) and, off the main
///    thread, the iCloud Drive token and ubiquity container.
enum CloudSyncEntitlementProbe {
    static let containerIdentifier = "iCloud.com.local.textview"

    static func run() async -> CloudSyncAvailability {
        let local = await Task.detached(priority: .utility) { Self.localChecks() }.value
        let driveEntitled: Bool
        switch local {
        case let .failed(status): return status
        case let .passed(drive): driveEntitled = drive
        }
        // Safe only now: the process is signed with the CloudKit entitlement for this container.
        let container = CKContainer(identifier: containerIdentifier)
        let status: CKAccountStatus
        do { status = try await container.accountStatus() } catch { return .couldNotDetermine }
        switch status {
        case .available: break
        case .noAccount: return .notSignedIn
        case .restricted: return .restricted
        case .temporarilyUnavailable: return .temporarilyUnavailable
        case .couldNotDetermine: return .couldNotDetermine
        @unknown default: return .couldNotDetermine
        }
        let account: String
        do { account = try await container.userRecordID().recordName } catch { return .couldNotDetermine }
        let token = await Task.detached(priority: .utility) { () -> Data? in
            guard driveEntitled, let token = Self.currentUbiquityToken(),
                  FileManager.default.url(forUbiquityContainerIdentifier: Self.containerIdentifier) != nil else { return nil }
            return token
        }.value
        return .available(CloudSyncCapabilities(
            containerIdentifier: containerIdentifier, accountRecordName: account, ubiquityToken: token
        ))
    }

    /// The archived iCloud Drive identity of the signed-in account; nil when iCloud Drive is off.
    static func currentUbiquityToken() -> Data? {
        guard let token = FileManager.default.ubiquityIdentityToken else { return nil }
        return try? NSKeyedArchiver.archivedData(withRootObject: token, requiringSecureCoding: false)
    }

    private enum LocalResult: Sendable {
        /// Signed for CloudKit; the associated value says whether iCloud Drive is entitled too.
        case passed(Bool)
        case failed(CloudSyncAvailability)
    }

    /// Blocking I/O (executable, profile): never on the main thread.
    private static func localChecks() -> LocalResult {
        #if targetEnvironment(simulator)
        // Simulator builds are not distribution-signed; treat as unsigned.
        return .failed(.unsignedBuild)
        #else
        guard let executable = Bundle.main.executableURL, let bundleID = Bundle.main.bundleIdentifier,
              let running = RunningImage.main() else { return .failed(.unsignedBuild) }
        // A host such as LiveContainer loads this app's binary into its own process, whose
        // entitlements are the host's.
        guard let bundlePath = canonicalPath(executable.path), bundlePath == canonicalPath(running.path) else {
            return .failed(.hostedContainer)
        }
        guard let data = try? Data(contentsOf: executable, options: .alwaysMapped) else { return .failed(.unsignedBuild) }
        let granted: CloudSyncCodeSignature.Entitlements
        switch CloudSyncCodeSignature.entitlements(executable: data, cpuType: running.cpuType, cpuSubtype: running.cpuSubtype) {
        case let .success(entitlements): granted = entitlements
        case .failure(.noMatchingSlice): return .failed(.hostedContainer)
        case .failure: return .failed(.unsignedBuild)
        }
        guard let applicationID = granted.applicationIdentifier,
              ProvisioningProfile.matchesApplicationIdentifier(applicationID, bundleID: bundleID) else {
            return .failed(.unsignedBuild)
        }
        // Development, Ad-Hoc and Enterprise builds carry embedded.mobileprovision; App Store and
        // TestFlight builds do not (Apple strips it when re-signing). When present it must be valid
        // and authorize what the signature claims.
        let profile: ProvisioningProfile?
        if Bundle.main.url(forResource: "embedded", withExtension: "mobileprovision") != nil {
            guard let loaded = ProvisioningProfile.load(bundleID: bundleID) else { return .failed(.unsignedBuild) }
            profile = loaded
        } else {
            profile = nil
        }
        guard granted.iCloudServices.contains("CloudKit"), granted.iCloudContainers.contains(containerIdentifier),
              profile?.permits(service: "CloudKit", container: containerIdentifier) ?? true else {
            return .failed(.missingEntitlement)
        }
        guard granted.apsEnvironment?.isEmpty == false, profile?.allowsPush ?? true else {
            return .failed(.missingPushEntitlement)
        }
        let drive = granted.iCloudServices.contains("CloudDocuments")
            && granted.ubiquityContainers.contains(containerIdentifier)
            && (profile?.permits(service: "CloudDocuments", container: containerIdentifier) ?? true)
        return .passed(drive)
        #endif
    }

    private static func canonicalPath(_ path: String) -> String? {
        guard let resolved = realpath(path, nil) else { return nil }
        defer { free(resolved) }
        return String(cString: resolved)
    }
}

/// The process's main image as dyld loaded it: path and the CPU type of the running slice.
private struct RunningImage {
    let path: String
    let cpuType: Int32
    let cpuSubtype: Int32

    static func main() -> RunningImage? {
        // dyld's image 0 is the main executable.
        guard _dyld_image_count() > 0, let header = _dyld_get_image_header(0), let name = _dyld_get_image_name(0) else {
            return nil
        }
        return RunningImage(path: String(cString: name), cpuType: header.pointee.cputype, cpuSubtype: header.pointee.cpusubtype)
    }
}

// MARK: Provisioning profile

/// `embedded.mobileprovision`: a CMS envelope around an XML plist. Absent in unsigned builds.
private struct ProvisioningProfile {
    let entitlements: [String: Any]

    static func load(bundleID: String) -> ProvisioningProfile? {
        guard let url = Bundle.main.url(forResource: "embedded", withExtension: "mobileprovision"),
              let data = try? Data(contentsOf: url),
              let start = data.range(of: Data("<?xml".utf8)),
              let end = data.range(of: Data("</plist>".utf8), options: [], in: start.lowerBound..<data.endIndex),
              let plist = try? PropertyListSerialization.propertyList(
                  from: data.subdata(in: start.lowerBound..<end.upperBound), options: [], format: nil
              ) as? [String: Any],
              let entitlements = plist["Entitlements"] as? [String: Any] else { return nil }
        if let expiry = plist["ExpirationDate"] as? Date, expiry < Date() { return nil }
        guard let applicationID = entitlements[CloudSyncCodeSignature.Entitlements.applicationIdentifierKey] as? String,
              Self.matchesApplicationIdentifier(applicationID, bundleID: bundleID) else { return nil }
        return ProvisioningProfile(entitlements: entitlements)
    }

    static func matchesApplicationIdentifier(_ applicationID: String, bundleID: String) -> Bool {
        guard let dot = applicationID.firstIndex(of: ".") else { return false }
        let pattern = String(applicationID[applicationID.index(after: dot)...])
        return matches(bundleID, pattern: pattern)
    }

    func permits(service: String, container: String) -> Bool {
        let granted = CloudSyncCodeSignature.Entitlements(plist: entitlements)
        let containers = service == "CloudDocuments" ? granted.ubiquityContainers : granted.iCloudContainers
        return (granted.iCloudServices.contains(service) || granted.iCloudServices.contains("*"))
            && containers.contains { Self.matches(container, pattern: $0) }
    }

    var allowsPush: Bool {
        CloudSyncCodeSignature.Entitlements(plist: entitlements).apsEnvironment?.isEmpty == false
    }

    private static func matches(_ value: String, pattern: String) -> Bool {
        pattern.hasSuffix("*") ? value.hasPrefix(String(pattern.dropLast())) : value == pattern
    }
}

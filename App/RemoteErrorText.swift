import Foundation
import ReaderCore
import RemoteKit

enum RemoteErrorText {
    static func title(for error: Error) -> String {
        if isCancellation(error) { return String(localized: "작업 취소") }
        if let remote = error as? RemoteLibraryError {
            switch remote.category {
            case .authentication: return String(localized: "로그인 실패")
            case .connection: return String(localized: "연결 실패")
            case .server: return String(localized: "서버 오류")
            case .configuration: return String(localized: "서버 설정 오류")
            case .content: return String(localized: "가져오기 실패")
            }
        }
        switch error {
        case is RemoteCredentialStore.StoreError: return String(localized: "로그인 정보 오류")
        case is RemoteServerStore.StoreError, is RemoteServer.ConfigurationError: return String(localized: "서버 설정 오류")
        case is RemoteBackupService.BackupError, is LibraryBackupSnapshot.BackupError: return String(localized: "백업 오류")
        default: return String(localized: "가져오기 실패")
        }
    }

    static func message(for error: Error) -> String {
        if isCancellation(error) { return String(localized: "작업을 취소했어요.") }
        switch error {
        case RemoteLibraryError.plaintextCredentialsNotAllowed:
            return String(localized: "로그인 정보를 보내려면 HTTPS 주소를 사용하거나 서버 설정에서 ‘암호화되지 않은 연결 허용’을 켜 주세요.")
        case let error as RemoteLibraryError: return error.errorDescription ?? fallback
        case let error as FileImportError: return error.errorDescription ?? fallback
        case let error as LibraryStoreError: return error.errorDescription ?? fallback
        case let error as RemoteCredentialStore.StoreError: return error.errorDescription ?? fallback
        case let error as RemoteServerStore.StoreError: return error.errorDescription ?? fallback
        case let error as RemoteBackupService.BackupError: return error.errorDescription ?? fallback
        case let error as RemoteServer.ConfigurationError:
            switch error {
            case .endpointMustBeAbsoluteWithHost: return String(localized: "스킴과 호스트가 있는 전체 서버 주소를 입력해 주세요.")
            case .endpointSchemeNotAllowed: return String(localized: "선택한 연결 방식에 맞는 주소를 입력해 주세요. WebDAV와 OPDS는 HTTP(S), SMB는 smb:// 주소를 사용해요.")
            case .endpointContainsUserInfo: return String(localized: "서버 주소에 로그인 정보를 넣을 수 없어요. 사용자 이름과 비밀번호를 따로 입력해 주세요.")
            case .endpointContainsQueryOrFragment: return String(localized: "서버 주소에 물음표(?)나 번호 기호(#) 뒤의 내용을 넣을 수 없어요.")
            }
        case let error as LibraryBackupSnapshot.BackupError:
            switch error {
            case .unsupportedVersion(let version): return String(localized: "이 앱에서 지원하지 않는 백업 버전이에요. (버전 \(version))")
            case .malformed: return String(localized: "올바른 Text View 백업 파일이 아니에요.")
            }
        default:
            // Foundation errors can contain a server URL; never expose arbitrary descriptions.
            return fallback
        }
    }

    private static let fallback = String(localized: "요청을 완료하지 못했어요. 잠시 후 다시 시도해 주세요.")

    private static func isCancellation(_ error: Error) -> Bool {
        error is CancellationError || (error as? URLError)?.code == .cancelled
    }
}

import ReaderCore
import RemoteKit

enum RemoteLibraryCapabilities {
    #if canImport(AMSMB2)
    static let supportsSMB = true
    static let smbTransport: (any SMBTransport)? = AMSMB2Transport.shared
    #else
    static let supportsSMB = false
    static let smbTransport: (any SMBTransport)? = nil
    #endif

    static func supports(_ kind: RemoteServer.Kind) -> Bool {
        kind != .smb || supportsSMB
    }
}

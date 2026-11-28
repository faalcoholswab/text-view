import Foundation
import UIKit

@MainActor
enum AppVersionInfo {
    static let footer: String = {
        let unknown = String(localized: "알 수 없음")
        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? unknown
        let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? unknown
        let system = UIDevice.current.systemVersion
        return String(localized: "Text View v\(version) (build \(build)) · iOS \(system)")
    }()
}

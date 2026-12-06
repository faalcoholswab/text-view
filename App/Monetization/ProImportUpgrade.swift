import MonetizationKit

@MainActor
enum ProImportUpgrade {
    private static var offered: (feature: ProFeature, notice: String)?

    nonisolated static func feature(of error: Error) -> ProFeature? {
        if case let FileImportError.requiresPro(feature, _) = error { return feature }
        return nil
    }

    static func offer(_ feature: ProFeature?, notice: String?) {
        if let feature, let notice { offered = (feature, notice) } else { offered = nil }
    }

    static func feature(for notice: String?) -> ProFeature? {
        guard let notice, let offered, offered.notice == notice,
              !ProAccessSnapshot.shared.allows(offered.feature) else { return nil }
        return offered.feature
    }
}
import MonetizationKit

/// The typed lookup behind the upgrade action after an import was refused for Pro. Nothing here
/// presents: the scene that shows the import notice offers a button and owns the upgrade sheet,
/// which it presents only after that tap and once the notice has gone away (never over the app
/// lock). Launch-time and inbox imports therefore never pop anything up.
///
/// The import report carries the typed feature (`feature(of:)` per failure), independent of
/// how many messages the notice shows, and hands it over with the notice text (`offer`); the
/// notice's alert asks `feature(for:)` whether to show the button.
@MainActor
enum ProImportUpgrade {
    private static var offered: (feature: ProFeature, notice: String)?

    /// The Pro feature an import failure was refused for, if it was.
    nonisolated static func feature(of error: Error) -> ProFeature? {
        if case let FileImportError.requiresPro(feature, _) = error { return feature }
        return nil
    }

    /// Ties the report's Pro refusal (if any) to the notice that reports it; any other notice
    /// offers nothing.
    static func offer(_ feature: ProFeature?, notice: String?) {
        if let feature, let notice { offered = (feature, notice) } else { offered = nil }
    }

    /// The Pro feature behind the import report shown as `notice`, while Pro is still locked.
    static func feature(for notice: String?) -> ProFeature? {
        guard let notice, let offered, offered.notice == notice,
              !ProAccessSnapshot.shared.allows(offered.feature) else { return nil }
        return offered.feature
    }
}
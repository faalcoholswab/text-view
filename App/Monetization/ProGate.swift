import MonetizationKit
import SwiftUI

/// Gating for one view: resolves the store (environment first, then the app's store), checks
/// features, and turns a blocked action into the contextual upgrade sheet. Nothing here presents
/// anything on its own; only a user's tap on a Pro control does.
///
///     @Environment(ProAccessStore.self) private var proAccess: ProAccessStore?
///     @State private var upgrade: ProFeature?
///     private var pro: ProGate { ProGate(store: proAccess, upgrade: $upgrade) }
///     …
///     .proUpgradeSheet($upgrade)
@MainActor
struct ProGate {
    private let store: ProAccessStore?
    private let upgrade: Binding<ProFeature?>
    private let inOpenReader: Bool

    /// - Parameter inOpenReader: For a reader's own views: its session features
    ///   (`ProFeature.readerSessionFeatures`) stay available until it closes if Pro is lost while
    ///   it is open. Every other feature, and every gate elsewhere, uses the resolved entitlement.
    init(store: ProAccessStore?, upgrade: Binding<ProFeature?>, inOpenReader: Bool = false) {
        self.store = store ?? ProAccessStore.current
        self.upgrade = upgrade
        self.inOpenReader = inOpenReader
    }

    func allows(_ feature: ProFeature) -> Bool {
        if inOpenReader {
            return store?.allowsInOpenReader(feature) ?? ProAccessSnapshot.shared.allowsInOpenReader(feature)
        }
        return store?.allows(feature) ?? ProAccessSnapshot.shared.allows(feature)
    }

    /// Whether `feature` shows a Pro badge.
    func isLocked(_ feature: ProFeature) -> Bool { !allows(feature) }

    /// Runs `action` when allowed, otherwise asks to upgrade.
    func run(_ feature: ProFeature, _ action: () -> Void) {
        if allows(feature) { action() } else { present(feature) }
    }

    /// Runs `action` when the decision allows it, otherwise asks to upgrade for its feature.
    func run(_ decision: GateDecision, _ action: () -> Void) {
        switch decision {
        case .allowed: action()
        case let .requiresPro(feature): run(feature, action)
        }
    }

    func present(_ feature: ProFeature) {
        upgrade.wrappedValue = feature
    }

    /// A binding that refuses switching to a Pro value without Pro (asking to upgrade instead).
    /// Keeping the current value or choosing a free one always goes through, so settings kept
    /// from an earlier Pro period stay as they are and can always be turned off.
    func binding<Value: Equatable>(
        _ base: Binding<Value>, _ feature: ProFeature, isProValue: @escaping (Value) -> Bool
    ) -> Binding<Value> {
        let gate = self
        return Binding(
            get: { base.wrappedValue },
            set: { newValue in
                if newValue == base.wrappedValue || !isProValue(newValue) || gate.allows(feature) {
                    base.wrappedValue = newValue
                } else {
                    gate.present(feature)
                }
            }
        )
    }

    /// A toggle binding whose "on" needs `feature`.
    func toggle(_ base: Binding<Bool>, _ feature: ProFeature) -> Binding<Bool> {
        binding(base, feature) { $0 }
    }
}

/// The small "PRO" capsule next to a gated control.
struct ProBadge: View {
    var body: some View {
        Text(verbatim: "PRO")
            .font(.caption2.weight(.heavy))
            .tracking(0.5)
            .foregroundStyle(.white)
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(
                LinearGradient(colors: [.orange, .pink], startPoint: .leading, endPoint: .trailing),
                in: Capsule()
            )
            .fixedSize()
            .accessibilityLabel(Text("Pro 기능"))
    }
}

/// A row label followed by a Pro badge while locked.
struct ProLockedLabel: View {
    let title: LocalizedStringKey
    var systemImage: String?
    let locked: Bool

    init(_ title: LocalizedStringKey, systemImage: String? = nil, locked: Bool) {
        self.title = title
        self.systemImage = systemImage
        self.locked = locked
    }

    var body: some View {
        HStack(spacing: 6) {
            if let systemImage {
                Label(title, systemImage: systemImage)
            } else {
                Text(title)
            }
            if locked { ProBadge() }
        }
    }
}

/// A menu item label: menus draw only a title and a symbol, so a locked item shows a lock.
struct ProMenuLabel: View {
    let title: LocalizedStringKey
    var systemImage: String?
    let locked: Bool

    init(_ title: LocalizedStringKey, systemImage: String? = nil, locked: Bool) {
        self.title = title
        self.systemImage = systemImage
        self.locked = locked
    }

    var body: some View {
        if locked {
            Label(title, systemImage: "lock.fill")
                .accessibilityHint(Text("Pro 기능이에요. 누르면 자세한 안내를 볼 수 있어요."))
        } else if let systemImage {
            Label(title, systemImage: systemImage)
        } else {
            Text(title)
        }
    }
}

extension View {
    /// Presents the contextual upgrade sheet while `feature` is set; `onDismiss` runs once it has
    /// fully gone away.
    func proUpgradeSheet(_ feature: Binding<ProFeature?>, onDismiss: (() -> Void)? = nil) -> some View {
        sheet(item: feature, onDismiss: onDismiss) { feature in
            ProUpgradeSheet(feature: feature)
        }
    }
}

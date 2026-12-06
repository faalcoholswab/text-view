import MonetizationKit
import SwiftUI

@MainActor
struct ProGate {
    private let store: ProAccessStore?
    private let upgrade: Binding<ProFeature?>
    private let inOpenReader: Bool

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

    func isLocked(_ feature: ProFeature) -> Bool { !allows(feature) }

    func run(_ feature: ProFeature, _ action: () -> Void) {
        if allows(feature) { action() } else { present(feature) }
    }

    func run(_ decision: GateDecision, _ action: () -> Void) {
        switch decision {
        case .allowed: action()
        case let .requiresPro(feature): run(feature, action)
        }
    }

    func present(_ feature: ProFeature) {
        upgrade.wrappedValue = feature
    }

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

    func toggle(_ base: Binding<Bool>, _ feature: ProFeature) -> Binding<Bool> {
        binding(base, feature) { $0 }
    }
}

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
    func proUpgradeSheet(_ feature: Binding<ProFeature?>, onDismiss: (() -> Void)? = nil) -> some View {
        sheet(item: feature, onDismiss: onDismiss) { feature in
            ProUpgradeSheet(feature: feature)
        }
    }
}

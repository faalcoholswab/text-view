import DesignSystem
import Foundation
import Observation
import ReaderCore
import SwiftUI
import UIKit

enum ReaderTapZone: Equatable, Sendable {
    case previous, next, toggleChrome

    typealias Layout = ViewerSettings.ReaderBehavior.TapZoneLayout

    static let bottomStrip = Layout.bottomStrip
    static let leftStrip = Layout.leftStrip
    static let rightStrip = Layout.rightStrip

    static func classify(x: Double, y: Double, reversed: Bool, layout: Layout = .leftRight) -> ReaderTapZone {
        switch layout.action(x: x, y: y, reversed: reversed) {
        case .previous: return .previous
        case .next: return .next
        case .toggleChrome: return .toggleChrome
        }
    }

    static func classify(
        _ location: CGPoint, in size: CGSize, reversed: Bool, layout: Layout = .leftRight
    ) -> ReaderTapZone {
        guard size.width > 0, size.height > 0 else { return .toggleChrome }
        return classify(
            x: Double(location.x / size.width), y: Double(location.y / size.height),
            reversed: reversed, layout: layout
        )
    }
}

@MainActor
@Observable
final class ReaderChromeController {
    static let autoHideDelay: Duration = .seconds(3)

    private(set) var isVisible = true
    private(set) var isPinned = false
    private var moreMenuOwner: ObjectIdentifier?
    var isMoreMenuPresented: Bool { moreMenuOwner != nil }
    @ObservationIgnored private var autoHide = true
    @ObservationIgnored private var blocked = false
    @ObservationIgnored private var reduceMotion = false
    @ObservationIgnored private var hideTask: Task<Void, Never>?

    func configure(autoHide: Bool, blocked: Bool, pinned: Bool = false, reduceMotion: Bool = false) {
        self.autoHide = autoHide
        self.blocked = blocked
        self.reduceMotion = reduceMotion
        if isPinned != pinned { isPinned = pinned }
        if pinned { setVisible(true) }
        scheduleHide()
    }

    func show() {
        setVisible(true)
        scheduleHide()
    }

    func hide() {
        guard !isPinned else { return }
        cancelHide()
        setVisible(false)
    }

    func toggle() {
        if isVisible { hide() } else { show() }
    }

    func noteInteraction() {
        if isVisible { scheduleHide() }
    }

    func setMoreMenuPresented(_ presented: Bool, source: ObjectIdentifier) {
        if presented {
            moreMenuOwner = source
            cancelHide()
        } else if moreMenuOwner == source {
            moreMenuOwner = nil
            noteInteraction()
        }
    }

    func stop() {
        cancelHide()
    }

    private func setVisible(_ visible: Bool) {
        guard isVisible != visible else { return }
        if reduceMotion {
            isVisible = visible
        } else {
            withAnimation(FluidMotion.snappy) { isVisible = visible }
        }
    }

    private func cancelHide() {
        hideTask?.cancel()
        hideTask = nil
    }

    private func scheduleHide() {
        cancelHide()
        guard isVisible, autoHide, !blocked, !isPinned, !isMoreMenuPresented else { return }
        hideTask = Task { [weak self] in
            do { try await Task.sleep(for: Self.autoHideDelay) } catch { return }
            guard let self, !Task.isCancelled, self.autoHide, !self.blocked else { return }
            self.hideTask = nil
            self.setVisible(false)
        }
    }
}

// `UIApplication.isIdleTimerDisabled` is global; one reader must not release another's hold.
@MainActor
enum ReaderScreenAwake {
    private static var holders = 0

    static func acquire() {
        holders += 1
        apply()
    }

    static func release() {
        holders = max(holders - 1, 0)
        apply()
    }

    private static func apply() {
        UIApplication.shared.isIdleTimerDisabled = holders > 0
    }
}

@MainActor
private struct ReaderChromeModifier: ViewModifier {
    let controller: ReaderChromeController
    let palette: ReaderPalette
    let backsStatus: Bool
    let autoHide: Bool
    let blocked: Bool
    @Environment(\.accessibilityVoiceOverEnabled) private var voiceOver
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.scenePhase) private var scenePhase

    private struct Conditions: Equatable {
        let autoHide: Bool
        let blocked: Bool
        let voiceOver: Bool
        let reduceMotion: Bool
    }

    func body(content: Content) -> some View {
        let conditions = Conditions(
            autoHide: autoHide, blocked: blocked || scenePhase != .active,
            voiceOver: voiceOver, reduceMotion: reduceMotion
        )
        content
            .overlay {
                GeometryReader { proxy in
                    if !controller.isVisible {
                        let safeTop = proxy.safeAreaInsets.top
                        ReaderStatusCorners(palette: palette, backed: backsStatus, safeTop: safeTop)
                            .offset(y: -safeTop)
                            .transition(.opacity)
                    }
                }
                .allowsHitTesting(false)
            }
            .statusBarHidden(!controller.isVisible)
            .persistentSystemOverlays(controller.isVisible ? .automatic : .hidden)
            .onChange(of: conditions, initial: true) { _, conditions in
                controller.configure(
                    autoHide: conditions.autoHide, blocked: conditions.blocked,
                    pinned: conditions.voiceOver, reduceMotion: conditions.reduceMotion
                )
            }
            .onDisappear { controller.stop() }
    }
}

@MainActor
private struct ReaderKeepAwakeModifier: ViewModifier {
    let enabled: Bool
    let duringSpeech: Bool
    @Environment(\.scenePhase) private var scenePhase
    @Environment(PrivacyLockManager.self) private var privacyLock: PrivacyLockManager?
    @Environment(ReadingStatsStore.self) private var readingStats: ReadingStatsStore?
    @State private var holding = false

    private struct WakeRequest: Equatable {
        let policy: ReaderRemoteLifetimePolicy
        let localKeepAwake: Bool
        let duringSpeech: Bool
        let interactionRevision: UInt
        let remoteActivityRevision: UInt
    }

    private var lifetimePolicy: ReaderRemoteLifetimePolicy {
        ReaderRemoteLifetimePolicy(phase: scenePhase, isLocked: privacyLock?.isLocked ?? false)
    }

    func body(content: Content) -> some View {
        let policy = lifetimePolicy
        let request = WakeRequest(
            policy: policy,
            localKeepAwake: enabled,
            duringSpeech: duringSpeech,
            interactionRevision: policy.canKeepReaderAwake && enabled ? readingStats?.wakeInteractionRevision ?? 0 : 0,
            remoteActivityRevision: policy.canKeepReaderAwake && policy.keepsHostAlive
                ? ReaderRemoteHost.shared.wakeActivityRevision : 0
        )
        content
            .task(id: request) { await keepAwake() }
            .onDisappear { update(false) }
    }

    private func keepAwake() async {
        let start = ProcessInfo.processInfo.systemUptime
        while !Task.isCancelled {
            let policy = lifetimePolicy
            if policy.canKeepReaderAwake && duringSpeech {
                update(true)
                return
            }
            let remaining = policy.wakeRemaining(
                localKeepAwake: enabled, lastInteraction: readingStats?.lastInteractionUptime ?? start,
                lastRemoteStatus: policy.keepsHostAlive ? ReaderRemoteHost.shared.lastRemoteStatusUptime : nil,
                now: ProcessInfo.processInfo.systemUptime
            )
            update(remaining > 0)
            guard remaining > 0 else { return }
            do { try await Task.sleep(for: .seconds(remaining)) } catch { return }
        }
    }

    private func update(_ wants: Bool) {
        guard wants != holding else { return }
        holding = wants
        if wants { ReaderScreenAwake.acquire() } else { ReaderScreenAwake.release() }
    }
}

@MainActor
struct ReaderStatusFooter: View {
    nonisolated static let height: CGFloat = 18

    static func height(for size: DynamicTypeSize) -> CGFloat {
        let traits = UITraitCollection(preferredContentSizeCategory: UIContentSizeCategory(size))
        let scaled = UIFontMetrics(forTextStyle: .caption2).scaledValue(for: height, compatibleWith: traits)
        return ceil(max(height, scaled))
    }

    let text: String
    let palette: ReaderPalette
    var backed = false
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    var body: some View {
        let height = Self.height(for: dynamicTypeSize)
        Group {
            if text.isEmpty {
                Color.clear
            } else {
                Text(verbatim: text)
                    .truncationMode(.middle)
                    .modifier(ReaderStatusLabelStyle(palette: palette, backed: backed, height: height))
            }
        }
        .padding(.horizontal, ReadingSpacing.gutter)
        .frame(maxWidth: .infinity)
        .frame(height: height)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    static func bottomGap(safeBottom: CGFloat, footerHeight: CGFloat = height) -> CGFloat {
        if safeBottom >= footerHeight + 10 { return safeBottom - footerHeight }
        if safeBottom > 0 { return 10 }
        return 4
    }

    static func bottomGap(safeBottom: CGFloat, dynamicTypeSize: DynamicTypeSize) -> CGFloat {
        bottomGap(safeBottom: safeBottom, footerHeight: height(for: dynamicTypeSize))
    }

    static func reservedInset(safeBottom: CGFloat, footerHeight: CGFloat = height) -> CGFloat {
        max(0, bottomGap(safeBottom: safeBottom, footerHeight: footerHeight) + footerHeight - safeBottom)
    }

    static func reservedInset(safeBottom: CGFloat, dynamicTypeSize: DynamicTypeSize) -> CGFloat {
        reservedInset(safeBottom: safeBottom, footerHeight: height(for: dynamicTypeSize))
    }
}

@MainActor
private struct ReaderStatusLabelStyle: ViewModifier {
    let palette: ReaderPalette
    let backed: Bool
    let height: CGFloat

    func body(content: Content) -> some View {
        let label = content
            .font(ReadingTypography.statusFooter)
            .monospacedDigit()
            .lineLimit(1)
            .minimumScaleFactor(0.85)
        if backed {
            label
                .foregroundStyle(palette.text)
                .padding(.horizontal, ReadingSpacing.compact)
                .padding(.vertical, 2)
                .frame(minHeight: height)
                .background(palette.chromeBackground.opacity(palette.usesChromeMaterial ? 0.92 : 1), in: Capsule())
                .overlay { Capsule().strokeBorder(palette.chromeBorder, lineWidth: 0.5) }
        } else {
            label
                .foregroundStyle(palette.footerText)
                .frame(minHeight: height)
        }
    }
}

/// Battery and clock, in the strip that the hidden system status bar leaves free.
@MainActor
private struct ReaderStatusCorners: View {
    static let minimumHeight: CGFloat = 20
    let palette: ReaderPalette
    let backed: Bool
    let safeTop: CGFloat
    @Environment(ViewerSettingsStore.self) private var settings: ViewerSettingsStore?

    var body: some View {
        let style = ReaderStatusLabelStyle(palette: palette, backed: backed, height: ReaderStatusFooter.height)
        HStack(spacing: ReadingSpacing.compact) {
            if settings?.value.reader.showsStatusBattery == true {
                ReaderFooterBattery().modifier(style)
            }
            Spacer(minLength: 0)
            if settings?.value.reader.showsStatusClock == true {
                TimelineView(.everyMinute) { context in
                    Text(context.date, format: .dateTime.hour().minute())
                        .modifier(style)
                        .accessibilityLabel("현재 시각")
                        .accessibilityValue(Text(context.date, format: .dateTime.hour().minute()))
                }
            }
        }
        .dynamicTypeSize(...DynamicTypeSize.xLarge)
        .padding(.leading, ReadingSpacing.gutter)
        // Without a tall safe area the bookmark ribbon shares this corner.
        .padding(.trailing, safeTop < 32 ? 44 : ReadingSpacing.gutter)
        .frame(height: max(safeTop, Self.minimumHeight))
        .frame(maxWidth: .infinity)
        .allowsHitTesting(false)
    }
}

@MainActor
private struct ReaderFooterBattery: View {
    private let monitor = ReaderFooterBatteryMonitor.shared
    @State private var monitoring = false

    var body: some View {
        let percent = monitor.percent
        let iconLevel = percent.map { min(100, (($0 + 12) / 25) * 25) } ?? 0
        Label(percent.map { "\($0)%" } ?? "—", systemImage: "battery.\(iconLevel)")
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("배터리")
        .accessibilityValue(percent.map { String(localized: "\($0)퍼센트") } ?? String(localized: "정보 없음"))
        .onAppear {
            guard !monitoring else { return }
            monitoring = true
            monitor.acquire()
        }
        .onDisappear {
            guard monitoring else { return }
            monitoring = false
            monitor.release()
        }
    }
}

@MainActor
@Observable
private final class ReaderFooterBatteryMonitor {
    static let shared = ReaderFooterBatteryMonitor()
    private(set) var percent: Int?
    @ObservationIgnored private var holders = 0
    @ObservationIgnored private var wasEnabled = false
    @ObservationIgnored private var observers: [NSObjectProtocol] = []

    func acquire() {
        holders += 1
        guard holders == 1 else { return }
        let device = UIDevice.current
        wasEnabled = device.isBatteryMonitoringEnabled
        if !wasEnabled { device.isBatteryMonitoringEnabled = true }
        for name in [UIDevice.batteryLevelDidChangeNotification, UIApplication.didBecomeActiveNotification] {
            observers.append(NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.refresh() }
            })
        }
        refresh()
    }

    func release() {
        guard holders > 0 else { return }
        holders -= 1
        guard holders == 0 else { return }
        for observer in observers { NotificationCenter.default.removeObserver(observer) }
        observers.removeAll()
        if !wasEnabled { UIDevice.current.isBatteryMonitoringEnabled = false }
        percent = nil
    }

    private func refresh() {
        guard holders > 0 else { return }
        let level = UIDevice.current.batteryLevel
        percent = (0...1).contains(level) ? Int((level * 100).rounded()) : nil
    }
}

@MainActor
private struct ReaderStatusFooterModifier: ViewModifier {
    let text: String
    let palette: ReaderPalette
    let enabled: Bool
    let chromeVisible: Bool
    let reservesSpace: Bool
    let backed: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    func body(content: Content) -> some View {
        GeometryReader { proxy in
            let safeBottom = proxy.safeAreaInsets.bottom
            let reserve = enabled && reservesSpace
                ? ReaderStatusFooter.reservedInset(safeBottom: safeBottom, dynamicTypeSize: dynamicTypeSize)
                : 0
            ZStack(alignment: .bottom) {
                content
                    .padding(.bottom, reserve)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                if enabled && !chromeVisible {
                    ReaderStatusFooter(text: text, palette: palette, backed: backed)
                        .offset(
                            y: safeBottom - ReaderStatusFooter.bottomGap(
                                safeBottom: safeBottom, dynamicTypeSize: dynamicTypeSize
                            )
                        )
                        .transition(.opacity)
                }
            }
            .animation(FluidMotion.fade(FluidMotion.snappy, reduceMotion: reduceMotion), value: chromeVisible)
        }
    }
}

extension ViewerSettings.ReaderBehavior.ReadingGuideDimming {
    var overlayOpacity: Double {
        switch self {
        case .low: return 0.45
        case .medium: return 0.62
        case .high: return 0.78
        }
    }
}

enum ReaderSurfaceCoordinateSpace {
    static let name = "readerSurface"
}

@MainActor
private struct ReaderReadingGuideModifier: ViewModifier {
    let enabled: Bool
    let dimming: ViewerSettings.ReaderBehavior.ReadingGuideDimming
    let palette: ReaderPalette
    let onTap: ((CGPoint) -> Void)?

    func body(content: Content) -> some View {
        content.overlay {
            if enabled { ReaderReadingGuideOverlay(dimming: dimming, palette: palette, onTap: onTap) }
        }
    }
}

@MainActor
private struct ReaderReadingGuideOverlay: View {
    let dimming: ViewerSettings.ReaderBehavior.ReadingGuideDimming
    let palette: ReaderPalette
    let onTap: ((CGPoint) -> Void)?
    private static let dragThreshold: CGFloat = 5
    @Environment(ViewerSettingsStore.self) private var settings: ViewerSettingsStore?
    @State private var center = 0.4
    @State private var dragStart: Double?

    private var bandHeight: CGFloat {
        let text = settings?.value.text ?? ViewerSettings.Text()
        return CGFloat(text.fontSize * text.lineHeightMultiple * 3) + ReadingSpacing.compact
    }

    var body: some View {
        GeometryReader { proxy in
            let height = max(proxy.size.height, 1)
            let band = min(bandHeight, height)
            let centerY = clamped(center, height: height, band: band) * height
            let top = max(centerY - band / 2, 0)
            ZStack(alignment: .topLeading) {
                dimLayer(top: top, band: band, height: height)
                grip(height: height, band: band)
                    .position(x: proxy.size.width - ReadingSpacing.minTouchTarget / 2, y: centerY)
            }
        }
    }

    private func dimLayer(top: CGFloat, band: CGFloat, height: CGFloat) -> some View {
        let shade = palette.background.opacity(dimming.overlayOpacity)
        return VStack(spacing: 0) {
            shade.frame(height: top)
            Color.clear
                .frame(height: band)
                .overlay(alignment: .top) { palette.accent.opacity(0.35).frame(height: 1) }
                .overlay(alignment: .bottom) { palette.accent.opacity(0.35).frame(height: 1) }
            shade.frame(maxHeight: .infinity)
        }
        .frame(height: height, alignment: .top)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    private func grip(height: CGFloat, band: CGFloat) -> some View {
        let percent = Int((clamped(center, height: height, band: band) * 100).rounded())
        return Image(systemName: "line.3.horizontal")
            .font(.caption.weight(.semibold))
            .foregroundStyle(palette.secondary)
            .frame(width: 24, height: 36)
            .background(palette.chromeControlBackground.opacity(0.9), in: Capsule())
            .frame(width: ReadingSpacing.minTouchTarget, height: ReadingSpacing.minTouchTarget)
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: Self.dragThreshold)
                    .onChanged { value in
                        let start = dragStart ?? center
                        if dragStart == nil { dragStart = start }
                        center = clamped(start + value.translation.height / height, height: height, band: band)
                    }
                    .onEnded { _ in dragStart = nil }
                    .exclusively(before: SpatialTapGesture(
                        coordinateSpace: NamedCoordinateSpace.named(ReaderSurfaceCoordinateSpace.name)
                    ).onEnded { tap in onTap?(tap.location) })
            )
            .accessibilityElement()
            .accessibilityLabel("읽기 가이드")
            .accessibilityValue(Text("화면 위에서 \(percent)퍼센트"))
            .accessibilityHint("위나 아래로 쓸어 가이드를 옮겨요.")
            .accessibilityAdjustableAction { direction in
                let step = Double(band / height)
                switch direction {
                case .increment: center = clamped(center + step, height: height, band: band)
                case .decrement: center = clamped(center - step, height: height, band: band)
                @unknown default: break
                }
            }
    }

    private func clamped(_ value: Double, height: CGFloat, band: CGFloat) -> Double {
        let half = Double(band / height) / 2
        guard value.isFinite, half < 0.5 else { return 0.5 }
        return min(max(value, half), 1 - half)
    }
}

@MainActor
private struct ReaderHUDSurfaceModifier: ViewModifier {
    let palette: ReaderPalette
    let edge: VerticalEdge
    let speechActive: Bool
    @Environment(\.displayScale) private var displayScale

    private var hairlineHeight: CGFloat {
        displayScale > 0 ? 1 / displayScale : 0.5
    }

    func body(content: Content) -> some View {
        let usesMaterial = palette.usesChromeMaterial && palette.chromeSurfaceOpacity < 0.9
            && !speechActive && !ReaderPowerPolicy.shared.reduced
        content
            .background {
                Group {
                    if usesMaterial {
                        Rectangle()
                            .fill(.ultraThinMaterial)
                            .environment(\.colorScheme, palette.isDark ? .dark : .light)
                            .overlay { palette.chromeBackground.opacity(palette.chromeSurfaceOpacity) }
                    } else {
                        palette.chromeBackground
                    }
                }
                .overlay(alignment: edge == .top ? .bottom : .top) {
                    palette.chromeBorder.frame(height: hairlineHeight)
                }
                .ignoresSafeArea(edges: edge == .top ? .top : .bottom)
            }
            .foregroundStyle(palette.text)
    }
}

@MainActor
struct ReaderHUDIconButtonStyle: ButtonStyle {
    let palette: ReaderPalette

    func makeBody(configuration: Configuration) -> some View {
        ReaderHUDIconButtonBody(configuration: configuration, palette: palette)
    }
}

@MainActor
private struct ReaderHUDIconButtonBody: View {
    let configuration: ButtonStyleConfiguration
    let palette: ReaderPalette
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        configuration.label
            .font(ReadingTypography.chromeIcon)
            .imageScale(.medium)
            .symbolRenderingMode(.monochrome)
            .frame(minWidth: 44, minHeight: 44)
            .background {
                if configuration.isPressed && isEnabled {
                    RoundedRectangle(cornerRadius: ReadingSpacing.compact, style: .continuous)
                        .fill(palette.chromeControlBackground)
                }
            }
            .contentShape(Rectangle())
            .opacity(isEnabled ? 1 : 0.35)
            .animation(
                configuration.isPressed ? nil : FluidMotion.fade(FluidMotion.snappy, reduceMotion: reduceMotion),
                value: configuration.isPressed
            )
    }
}

@MainActor
private struct ReaderTopBarVisibilityModifier: ViewModifier {
    let visible: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func body(content: Content) -> some View {
        content
            .opacity(visible ? 1 : 0)
            .offset(y: visible || reduceMotion ? 0 : -ReadingSpacing.compact)
            .allowsHitTesting(visible)
            .accessibilityHidden(!visible)
    }
}

extension View {
    @MainActor
    func readerTopBarVisibility(_ visible: Bool) -> some View {
        modifier(ReaderTopBarVisibilityModifier(visible: visible))
    }

    @MainActor
    func readerChrome(
        _ controller: ReaderChromeController, palette: ReaderPalette, backsStatus: Bool = false, autoHide: Bool, blocked: Bool
    ) -> some View {
        modifier(ReaderChromeModifier(
            controller: controller, palette: palette, backsStatus: backsStatus, autoHide: autoHide, blocked: blocked
        ))
    }

    @MainActor
    func readerKeepsScreenAwake(_ enabled: Bool, duringSpeech: Bool = false) -> some View {
        modifier(ReaderKeepAwakeModifier(enabled: enabled, duringSpeech: duringSpeech))
    }

    @MainActor
    func readerStatusFooter(
        _ text: String, palette: ReaderPalette, enabled: Bool, chromeVisible: Bool, reservesSpace: Bool = true,
        backed: Bool = false
    ) -> some View {
        modifier(ReaderStatusFooterModifier(
            text: text, palette: palette, enabled: enabled, chromeVisible: chromeVisible,
            reservesSpace: reservesSpace, backed: backed
        ))
    }

    @MainActor
    func readerReadingGuide(
        enabled: Bool, dimming: ViewerSettings.ReaderBehavior.ReadingGuideDimming, palette: ReaderPalette,
        onTap: ((CGPoint) -> Void)? = nil
    ) -> some View {
        modifier(ReaderReadingGuideModifier(enabled: enabled, dimming: dimming, palette: palette, onTap: onTap))
    }

    @MainActor
    func readerHUDSurface(_ palette: ReaderPalette, edge: VerticalEdge, speechActive: Bool = false) -> some View {
        modifier(ReaderHUDSurfaceModifier(palette: palette, edge: edge, speechActive: speechActive))
    }
}

@MainActor
struct ReaderJumpReturnButton: View {
    let direction: ReaderJumpDirection
    let palette: ReaderPalette
    var historyLabels: [String] = []
    var onSelectHistory: ((Int) -> Void)? = nil
    var onClearHistory: (() -> Void)? = nil
    let action: () -> Void

    var body: some View {
        if !historyLabels.isEmpty, let onSelectHistory {
            pill.contextMenu {
                ForEach(historyLabels.indices, id: \.self) { index in
                    Button { onSelectHistory(index) } label: { Text(verbatim: historyLabels[index]) }
                }
                if let onClearHistory {
                    Button(role: .destructive, action: onClearHistory) {
                        Label("기록 지우기", systemImage: "trash")
                    }
                }
            }
        } else {
            pill
        }
    }

    @ViewBuilder
    private var pill: some View {
        let back = direction == .back
        let title: LocalizedStringKey = back ? "원래 자리로" : "이동한 곳으로"
        let hint: LocalizedStringKey = back ? "이동하기 전에 읽던 곳으로 돌아가요." : "돌아가기 전에 보던 곳으로 다시 가요."
        Button(action: action) {
            Label(title, systemImage: back ? "arrow.uturn.backward" : "arrow.uturn.forward")
                .font(.subheadline.weight(.semibold))
                .lineLimit(1)
                .padding(.horizontal, ReadingSpacing.item)
                .frame(minHeight: ReadingSpacing.minTouchTarget)
                .background(palette.chromeBackground, in: Capsule())
                .overlay { Capsule().strokeBorder(palette.chromeBorder, lineWidth: 1) }
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .foregroundStyle(palette.accent)
        .accessibilityHint(Text(hint))
    }
}

extension View {
    @MainActor
    func readerJumpReturn(
        _ direction: ReaderJumpDirection?, enabled: Bool, palette: ReaderPalette,
        historyLabels: [String] = [], onSelectHistory: ((Int) -> Void)? = nil,
        onClearHistory: (() -> Void)? = nil, action: @escaping () -> Void
    ) -> some View {
        overlay(alignment: .topLeading) {
            // SwiftUI ignores an alignment guide set inside `if` (FB13676056), so the stack carries it.
            ZStack {
                if enabled, let direction {
                    ReaderJumpReturnButton(
                        direction: direction, palette: palette, historyLabels: historyLabels,
                        onSelectHistory: onSelectHistory, onClearHistory: onClearHistory, action: action
                    )
                        .transition(.opacity)
                }
            }
            .padding(.leading, ReadingSpacing.item)
            .alignmentGuide(.top) { $0[.bottom] + ReadingSpacing.compact }
        }
    }
}

@MainActor
struct ReaderTopBar<Actions: View>: View {
    let title: String
    let palette: ReaderPalette
    let close: () -> Void
    @ViewBuilder let actions: () -> Actions
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    var body: some View {
        Group {
            if dynamicTypeSize.isAccessibilitySize {
                VStack(alignment: .leading, spacing: ReadingSpacing.tight) {
                    HStack(spacing: ReadingSpacing.compact) {
                        closeButton
                        Spacer(minLength: ReadingSpacing.tight)
                        ViewThatFits(in: .horizontal) {
                            actionRow
                            ScrollView(.horizontal, showsIndicators: false) {
                                actionRow
                            }
                            .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                    Text(title)
                        .font(.headline)
                        .foregroundStyle(palette.text)
                        .lineLimit(2)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, ReadingSpacing.compact)
                        .accessibilityAddTraits(.isHeader)
                }
            } else {
                HStack(spacing: ReadingSpacing.tight) {
                    closeButton
                    Text(title)
                        .font(.headline)
                        .foregroundStyle(palette.text)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .frame(maxWidth: .infinity)
                        .accessibilityAddTraits(.isHeader)
                    actionRow
                }
            }
        }
        .frame(minHeight: ReadingSpacing.minTouchTarget)
        .padding(.horizontal, ReadingSpacing.item)
        .padding(.vertical, ReadingSpacing.tight)
        .readerHUDSurface(palette, edge: .top)
        .tint(palette.accent)
    }

    private var closeButton: some View {
        Button(action: close) {
            Image(systemName: "xmark")
                .frame(width: 44, height: 44)
        }
        .buttonStyle(ReaderHUDIconButtonStyle(palette: palette))
        .foregroundStyle(palette.accent)
        .accessibilityLabel("닫기")
        .accessibilityHint("책을 닫고 서재로 돌아가요.")
    }

    private var actionRow: some View {
        HStack(spacing: 0) { actions() }
            .fixedSize(horizontal: true, vertical: false)
            .buttonStyle(ReaderHUDIconButtonStyle(palette: palette))
            .foregroundStyle(palette.accent)
    }
}

@MainActor
struct ReaderTopBarIcon: View {
    let title: LocalizedStringKey
    let systemImage: String

    var body: some View {
        Label(title, systemImage: systemImage)
            .labelStyle(.iconOnly)
            .font(ReadingTypography.chromeIcon)
            .imageScale(.medium)
            .symbolRenderingMode(.monochrome)
            .frame(minWidth: 44, minHeight: 44)
            .contentShape(Rectangle())
            .accessibilityLabel(Text(title))
    }
}

@MainActor
struct ReaderMenuAction {
    let title: String
    let systemImage: String
    var isEnabled = true
    var hint: String? = nil
    var bookmarkIntent: ReaderBookmarkIntent? = nil
    var speechIntent: ReaderSpeechIntent? = nil
    let action: @MainActor () -> Void

    func hasSamePresentation(as other: Self) -> Bool {
        title == other.title && systemImage == other.systemImage && isEnabled == other.isEnabled
            && hint == other.hint && bookmarkIntent == other.bookmarkIntent
            && speechIntent == other.speechIntent
    }
}

@MainActor
struct ReaderMoreMenu: View {
    let palette: ReaderPalette
    let chrome: ReaderChromeController
    let actions: [ReaderMenuAction]
    @Environment(\.readerBookActions) private var bookActions

    var body: some View {
        ReaderMoreMenuControl(palette: palette, chrome: chrome, actions: actions + bookActions)
            .frame(width: 44, height: 44)
    }
}

// SwiftUI `Menu` does not report dismissal; the native delegate can wait for the animation.
@MainActor
private struct ReaderMoreMenuControl: UIViewRepresentable {
    let palette: ReaderPalette
    let chrome: ReaderChromeController
    let actions: [ReaderMenuAction]
    @Environment(PrivacyLockManager.self) private var privacyLock: PrivacyLockManager?

    func makeUIView(context: Context) -> MenuButton {
        let button = MenuButton()
        button.setImage(UIImage(systemName: "ellipsis.circle"), for: .normal)
        button.setPreferredSymbolConfiguration(UIImage.SymbolConfiguration(textStyle: .body), forImageIn: .normal)
        button.accessibilityLabel = String(localized: "더 보기")
        button.showsMenuAsPrimaryAction = true
        button.menu = UIMenu(children: [UIDeferredMenuElement.uncached { [weak button] completion in
            completion(button?.makeMenuActions() ?? [])
        }])
        return button
    }

    func updateUIView(_ button: MenuButton, context: Context) {
        button.chrome = chrome
        button.privacyLock = privacyLock
        button.tintColor = UIColor(palette.accent)
        button.updateActions(actions)
    }

    static func dismantleUIView(_ button: MenuButton, coordinator: ()) {
        button.detach()
    }

    @MainActor
    final class MenuButton: UIButton {
        var chrome: ReaderChromeController?
        weak var privacyLock: PrivacyLockManager?
        private var actions: [ReaderMenuAction] = []
        private var isShowingMenu = false
        private var selectedAction: (@MainActor () -> Void)?

        func updateActions(_ newActions: [ReaderMenuAction]) {
            let presentationChanged = !actions.elementsEqual(newActions) { $0.hasSamePresentation(as: $1) }
            actions = newActions
            if isShowingMenu && presentationChanged {
                let children = makeMenuActions()
                contextMenuInteraction?.updateVisibleMenu { $0.replacingChildren(children) }
            }
        }

        func makeMenuActions() -> [UIMenuElement] {
            actions.map { item in
                UIAction(
                    title: item.title,
                    image: UIImage(systemName: item.systemImage),
                    discoverabilityTitle: item.hint,
                    attributes: item.isEnabled ? [] : .disabled
                ) { [weak self] _ in
                    guard let self, window != nil, privacyLock?.isLocked != true else { return }
                    if isShowingMenu { selectedAction = item.action }
                    else { item.action() }
                }
            }
        }

        override func contextMenuInteraction(
            _ interaction: UIContextMenuInteraction, willDisplayMenuFor configuration: UIContextMenuConfiguration,
            animator: (any UIContextMenuInteractionAnimating)?
        ) {
            super.contextMenuInteraction(interaction, willDisplayMenuFor: configuration, animator: animator)
            isShowingMenu = true
            chrome?.setMoreMenuPresented(true, source: ObjectIdentifier(self))
        }

        override func contextMenuInteraction(
            _ interaction: UIContextMenuInteraction, willEndFor configuration: UIContextMenuConfiguration,
            animator: (any UIContextMenuInteractionAnimating)?
        ) {
            super.contextMenuInteraction(interaction, willEndFor: configuration, animator: animator)
            if let animator {
                animator.addCompletion { [weak self] in self?.finishPresentation() }
            } else {
                finishPresentation()
            }
        }

        private func finishPresentation() {
            isShowingMenu = false
            chrome?.setMoreMenuPresented(false, source: ObjectIdentifier(self))
            let action = selectedAction
            selectedAction = nil
            if window != nil, privacyLock?.isLocked != true { action?() }
        }

        func detach() {
            selectedAction = nil
            guard isShowingMenu, let chrome else { return }
            isShowingMenu = false
            let source = ObjectIdentifier(self)
            Task { @MainActor in chrome.setMoreMenuPresented(false, source: source) }
        }
    }
}

@MainActor
struct ReaderBookmarkToggle: View {
    let position: UInt64?
    let bookmarks: [Bookmark]
    var isEnabled = true
    let perform: @MainActor (ReaderBookmarkIntent) -> Void

    var menuAction: ReaderMenuAction {
        let intent = position.map { ReaderBookmarkIntent(position: $0, bookmarks: bookmarks) }
        let isBookmarked = intent?.isRemoval == true
        return ReaderMenuAction(
            title: isBookmarked ? String(localized: "현재 위치의 책갈피 해제") : String(localized: "현재 위치에 책갈피 추가"),
            systemImage: isBookmarked ? "bookmark.fill" : "bookmark",
            isEnabled: isEnabled && intent != nil, bookmarkIntent: intent
        ) {
            if let intent { perform(intent) }
        }
    }

    var body: some View {
        let item = menuAction
        Button(action: item.action) {
            Image(systemName: item.systemImage)
                .accessibilityLabel(Text(verbatim: item.title))
        }
        .disabled(!item.isEnabled)
    }
}

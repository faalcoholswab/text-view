import DesignSystem
import Foundation
import Observation
import ReaderCore
import SwiftUI
import UIKit

/// What a single tap on the reading area does. Positions are normalized to 0...1 of the reading area.
enum ReaderTapZone: Equatable, Sendable {
    case previous, next, toggleChrome

    typealias Layout = ViewerSettings.ReaderBehavior.TapZoneLayout

    static let bottomStrip = Layout.bottomStrip
    static let leftStrip = Layout.leftStrip
    static let rightStrip = Layout.rightStrip

    /// Zones follow `layout` (see `TapZoneLayout.action(x:y:reversed:)`); `reversed` swaps previous and next
    /// for `leftRight` (left and right strips only) and `topBottom`.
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

/// Shows and hides a viewer's floating top and bottom bars. The bars appear when a book opens and
/// hide after `autoHideDelay` unless auto-hide is off or something on screen still needs them.
@MainActor
@Observable
final class ReaderChromeController {
    static let autoHideDelay: Duration = .seconds(3)

    private(set) var isVisible = true
    /// While pinned (VoiceOver is on) the bars stay up: page turns and toggles never hide them.
    private(set) var isPinned = false
    private var moreMenuOwner: ObjectIdentifier?
    var isMoreMenuPresented: Bool { moreMenuOwner != nil }
    @ObservationIgnored private var autoHide = true
    @ObservationIgnored private var blocked = false
    @ObservationIgnored private var reduceMotion = false
    @ObservationIgnored private var hideTask: Task<Void, Never>?

    /// `blocked` covers sheets, alerts, error states, slider scrubs, and other HUD interaction.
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

    /// Restarts the countdown after the reader touches a bar control.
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
            // Skip slide transitions under Reduce Motion; opacity-only overlays handle subtle crossfades.
            isVisible = visible
        } else {
            withAnimation(.easeInOut(duration: 0.22)) { isVisible = visible }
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

/// Counts holders that want the screen to stay on, so overlapping viewers never switch it off early.
/// `UIApplication.isIdleTimerDisabled` is app-wide: any other owner (Wi-Fi transfer) should hold through
/// `acquire()`/`release()` too instead of saving and restoring the flag, or the two can undo each other.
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
        // The countdown waits while the app is not in front, so the bars are still there on return.
        let conditions = Conditions(
            autoHide: autoHide, blocked: blocked || scenePhase != .active,
            voiceOver: voiceOver, reduceMotion: reduceMotion
        )
        content
            .statusBarHidden(!controller.isVisible)
            .persistentSystemOverlays(controller.isVisible ? .automatic : .hidden)
            .onChange(of: conditions, initial: true) { _, conditions in
                // VoiceOver has no tap zones, so its users always keep the bars within reach.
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
    @Environment(\.scenePhase) private var scenePhase
    @Environment(PrivacyLockManager.self) private var privacyLock: PrivacyLockManager?
    @Environment(ReadingStatsStore.self) private var readingStats: ReadingStatsStore?
    @State private var holding = false

    private struct WakeRequest: Equatable {
        let enabled: Bool
        let interactionRevision: UInt
    }

    /// A reader under the privacy lock is not being read, so it never keeps the screen on.
    private var wantsAwake: Bool {
        (enabled || remoteIsTurningPages) && scenePhase == .active && !(privacyLock?.isLocked ?? false)
    }

    /// Another device is connected as a page-turning remote. Auto-Lock would background the app and
    /// with it stop the remote host, so the screen stays on while it is in use; remote page turns
    /// count as interactions, so the usual idle limit still lets it sleep once reading stops.
    /// The host is not touched while hosting is off (its first use reads the Keychain).
    private var remoteIsTurningPages: Bool {
        ReaderRemoteHostPreference.shared.isEnabled && ReaderRemoteHost.shared.connectedRemotes > 0
    }

    func body(content: Content) -> some View {
        let request = WakeRequest(
            enabled: wantsAwake,
            interactionRevision: wantsAwake ? readingStats?.wakeInteractionRevision ?? 0 : 0
        )
        content
            .task(id: request) { await keepAwake(for: request) }
            .onDisappear { update(false) }
    }

    private func keepAwake(for request: WakeRequest) async {
        guard !Task.isCancelled else { return }
        guard request.enabled, wantsAwake else { update(false); return }

        let start = ProcessInfo.processInfo.systemUptime
        while !Task.isCancelled, wantsAwake {
            let lastInteraction = readingStats?.lastInteractionUptime ?? start
            let elapsed = ProcessInfo.processInfo.systemUptime - lastInteraction
            let remaining = ReadingStatsStore.wakeIdleLimit - elapsed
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

/// The thin one-line position line shown while the bars are hidden. It never takes touches.
@MainActor
struct ReaderStatusFooter: View {
    nonisolated static let height: CGFloat = 18

    /// Scaled height matching `ReadingTypography.statusFooter` for a SwiftUI `DynamicTypeSize`.
    static func height(for size: DynamicTypeSize) -> CGFloat {
        let traits = UITraitCollection(preferredContentSizeCategory: UIContentSizeCategory(size))
        let scaled = UIFontMetrics(forTextStyle: .caption2).scaledValue(for: height, compatibleWith: traits)
        return ceil(max(height, scaled))
    }

    let text: String
    let palette: ReaderPalette
    /// Over artwork (comics, PDF pages) the line gets a compact opaque backing so it stays legible.
    var backed = false
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(ViewerSettingsStore.self) private var settings: ViewerSettingsStore?

    private var showsClock: Bool { settings?.value.reader.showClock == true }
    private var showsBattery: Bool { settings?.value.reader.showBattery == true }
    private var showsProgress: Bool { settings?.value.reader.showFooterProgress != false }
    /// With every item switched off the line stays (so the text never moves) but draws nothing.
    private var showsAnything: Bool { showsProgress || showsClock || showsBattery }

    private var resolvedHeight: CGFloat {
        Self.height(for: dynamicTypeSize)
    }

    var body: some View {
        label
            .padding(.horizontal, ReadingSpacing.gutter)
            .frame(maxWidth: .infinity)
            .frame(height: resolvedHeight)
            .allowsHitTesting(false)
            .accessibilityElement(children: .combine)
            .accessibilityHidden(!showsClock && !showsBattery)
    }

    @ViewBuilder
    private var label: some View {
        let line = HStack(spacing: ReadingSpacing.compact) {
            if showsProgress {
                Text(verbatim: text)
                    .truncationMode(.middle)
                    .accessibilityHidden(true)
            }
            if showsClock {
                TimelineView(.everyMinute) { context in
                    Text(context.date, format: .dateTime.hour().minute())
                        .accessibilityLabel("현재 시각")
                        .accessibilityValue(Text(context.date, format: .dateTime.hour().minute()))
                }
                .layoutPriority(1)
            }
            if showsBattery {
                ReaderFooterBattery()
                    .layoutPriority(1)
            }
        }
        .font(ReadingTypography.statusFooter)
        .monospacedDigit()
        .lineLimit(1)
        if !showsAnything {
            Color.clear.frame(height: resolvedHeight)
        } else if backed {
            let backingOpacity = palette.usesChromeMaterial ? 0.92 : 1.0
            line
                .foregroundStyle(palette.text)
                .padding(.horizontal, ReadingSpacing.compact)
                .padding(.vertical, 2)
                .frame(minHeight: resolvedHeight)
                .background(palette.chromeBackground.opacity(backingOpacity), in: Capsule())
                .overlay {
                    Capsule()
                        .strokeBorder(palette.chromeBorder, lineWidth: 0.5)
                }
        } else {
            line
                .foregroundStyle(palette.footerText)
                .frame(minHeight: resolvedHeight)
        }
    }

    /// Distance from the screen's bottom edge to the footer. On screens with a home indicator the
    /// footer sits in the top of the bottom safe area, right under the text, clear of the indicator.
    static func bottomGap(safeBottom: CGFloat, footerHeight: CGFloat = height) -> CGFloat {
        if safeBottom >= footerHeight + 10 { return safeBottom - footerHeight }
        if safeBottom > 0 { return 10 }
        return 4
    }

    /// Distance from the screen's bottom edge to the footer for the given SwiftUI `DynamicTypeSize`.
    static func bottomGap(safeBottom: CGFloat, dynamicTypeSize: DynamicTypeSize) -> CGFloat {
        bottomGap(safeBottom: safeBottom, footerHeight: height(for: dynamicTypeSize))
    }

    /// Extra room the text needs above the bottom safe area so the footer never covers a line.
    static func reservedInset(safeBottom: CGFloat, footerHeight: CGFloat = height) -> CGFloat {
        max(0, bottomGap(safeBottom: safeBottom, footerHeight: footerHeight) + footerHeight - safeBottom)
    }

    /// Extra room the text needs above the bottom safe area for the given SwiftUI `DynamicTypeSize`.
    static func reservedInset(safeBottom: CGFloat, dynamicTypeSize: DynamicTypeSize) -> CGFloat {
        reservedInset(safeBottom: safeBottom, footerHeight: height(for: dynamicTypeSize))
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

/// UIDevice monitoring is global; the last footer restores the pre-existing ownership state.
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
        // The container reads the parent's safe area, so the reserved padding never feeds back into it.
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
            .animation(reduceMotion ? .easeInOut(duration: 0.12) : .easeInOut(duration: 0.22), value: chromeVisible)
        }
    }
}

extension ViewerSettings.ReaderBehavior.ReadingGuideDimming {
    /// Opacity of the background color laid over text outside the band.
    var overlayOpacity: Double {
        switch self {
        case .low: return 0.45
        case .medium: return 0.62
        case .high: return 0.78
        }
    }
}

/// The coordinate space a reader names on its full-screen reading surface (`.coordinateSpace(.named(name))`);
/// taps on the reading guide's grip are reported in it.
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

/// The dimmed areas never take touches, so taps still turn pages and toggle the bars; only the
/// trailing grip moves the band, by dragging or with the VoiceOver adjustable action. A tap on the
/// grip that does not move goes to `onTap`, so the grip's area still turns pages like the rest.
@MainActor
private struct ReaderReadingGuideOverlay: View {
    let dimming: ViewerSettings.ReaderBehavior.ReadingGuideDimming
    let palette: ReaderPalette
    let onTap: ((CGPoint) -> Void)?
    /// Movement before the grip takes a touch as a drag rather than a tap.
    private static let dragThreshold: CGFloat = 5
    @Environment(ViewerSettingsStore.self) private var settings: ViewerSettingsStore?
    /// Band center as a fraction of the surface height.
    @State private var center = 0.4
    @State private var dragStart: Double?

    /// About three lines of the current text settings.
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

/// Consistent 44pt icon button styling with non-layout-shifting pressed feedback and disabled dimming.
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
            .animation(.easeOut(duration: 0.1), value: configuration.isPressed)
    }
}

extension View {
    /// Keep the native menu's anchor mounted even if the chrome countdown expires.
    func readerTopBarVisibility(_ visible: Bool) -> some View {
        opacity(visible ? 1 : 0)
            .allowsHitTesting(visible)
            .accessibilityHidden(!visible)
    }

    /// Floating-bar behavior for a reader: hides the status bar and home indicator with the bars and
    /// runs the auto-hide countdown. The viewer draws its own bars as overlays from `controller.isVisible`.
    @MainActor
    func readerChrome(_ controller: ReaderChromeController, autoHide: Bool, blocked: Bool) -> some View {
        modifier(ReaderChromeModifier(controller: controller, autoHide: autoHide, blocked: blocked))
    }

    /// Keeps the screen on while `enabled`, active, and within the interaction idle limit.
    @MainActor
    func readerKeepsScreenAwake(_ enabled: Bool) -> some View {
        modifier(ReaderKeepAwakeModifier(enabled: enabled))
    }

    /// Shows `ReaderStatusFooter` while the bars are hidden. With `reservesSpace` the content keeps a
    /// constant bottom inset whenever the footer is enabled, so toggling the bars never moves the text;
    /// `backed` keeps the line legible over pages that extend behind it.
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

    /// Reading guide: a clear band about three lines tall over the reading surface, the rest dimmed
    /// toward the background. Attach it to the reading surface only (not the bars), so the bars stay bright.
    /// `onTap` receives taps on the grip, in `ReaderSurfaceCoordinateSpace`, for the reader's tap zones.
    @MainActor
    func readerReadingGuide(
        enabled: Bool, dimming: ViewerSettings.ReaderBehavior.ReadingGuideDimming, palette: ReaderPalette,
        onTap: ((CGPoint) -> Void)? = nil
    ) -> some View {
        modifier(ReaderReadingGuideModifier(enabled: enabled, dimming: dimming, palette: palette, onTap: onTap))
    }

    /// Palette surface for a floating reader bar; the fill reaches into the screen edge.
    @MainActor
    func readerHUDSurface(_ palette: ReaderPalette, edge: VerticalEdge, speechActive: Bool = false) -> some View {
        modifier(ReaderHUDSurfaceModifier(palette: palette, edge: edge, speechActive: speechActive))
    }
}

/// Pill over the bottom bar that returns to the reading place before a jump (contents, search,
/// bookmark, slider, link), or, after going back, forward again to where the jump landed.
@MainActor
struct ReaderJumpReturnButton: View {
    let direction: ReaderJumpDirection
    let palette: ReaderPalette
    let action: () -> Void

    var body: some View {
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
    /// Floats `ReaderJumpReturnButton` just above this view (the reader's bottom bar), at the leading edge.
    @MainActor
    func readerJumpReturn(
        _ direction: ReaderJumpDirection?, palette: ReaderPalette, action: @escaping () -> Void
    ) -> some View {
        overlay(alignment: .topLeading) {
            // SwiftUI ignores an alignment guide set inside `if` (FB13676056), so the stack carries it.
            ZStack {
                if let direction {
                    ReaderJumpReturnButton(direction: direction, palette: palette, action: action)
                        .transition(.opacity)
                }
            }
            .padding(.leading, ReadingSpacing.item)
            .alignmentGuide(.top) { $0[.bottom] + ReadingSpacing.compact }
        }
    }
}

/// Floating top bar shared by the viewers: close button, book title, and the viewer's actions.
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
    var isLocked = false
    var hint: String? = nil
    var bookmarkIntent: ReaderBookmarkIntent? = nil
    var speechIntent: ReaderSpeechIntent? = nil
    let action: @MainActor () -> Void

    func hasSamePresentation(as other: Self) -> Bool {
        title == other.title && systemImage == other.systemImage && isEnabled == other.isEnabled
            && isLocked == other.isLocked && hint == other.hint && bookmarkIntent == other.bookmarkIntent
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

/// SwiftUI Menu doesn't report open or dismiss. Use the native pull-down button's delegate so
/// reading time and page commands can stay blocked until the dismissal animation finishes.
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
                    image: UIImage(systemName: item.isLocked ? "lock.fill" : item.systemImage),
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
            // Menu commands can show a sheet or start auto-scroll only after dismissal.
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

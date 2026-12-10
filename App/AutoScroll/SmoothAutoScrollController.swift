import Foundation
import Observation
import QuartzCore
import ReaderCore
import UIKit
import UIKit.UIGestureRecognizerSubclass
import WebKit

@MainActor
struct SmoothAutoScrollTarget {
    struct Snapshot {
        let offset: CGFloat
        let minimum: CGFloat
        let maximum: CGFloat
        let isInteracting: Bool
    }

    struct Run: Equatable {
        let id: Int
        let pointsPerSecond: Double
    }

    let interactionView: @MainActor () -> UIView?
    let snapshot: @MainActor () -> Snapshot?
    let setOffset: @MainActor (CGFloat) -> Void
    var dwells = false
    var observeMaximum: (@MainActor ((@MainActor () -> Void)?) -> Void)?
    // The page animates a moving run itself; `nil` halts it. Completion arrives through `bridgeRunDidEnd`.
    var drive: (@MainActor (Run?) -> Void)?

    static func bridge(
        _ view: UIScrollView, extent: @escaping @MainActor () -> (offset: CGFloat, maximum: CGFloat)?,
        drive: @escaping @MainActor (Run?) -> Void
    ) -> Self {
        var target = Self(
            interactionView: { [weak view] in view },
            snapshot: { [weak view] in
                guard let view, view.window != nil, let extent = extent() else { return nil }
                return Snapshot(
                    offset: extent.offset, minimum: 0, maximum: extent.maximum, isInteracting: isInteracting(view)
                )
            },
            setOffset: { _ in }
        )
        target.drive = drive
        return target
    }

    static func scrollView(_ view: UIScrollView) -> Self {
        Self(
            interactionView: { [weak view] in view },
            snapshot: { [weak view] in view.flatMap { scrollSnapshot($0) } },
            setOffset: { [weak view] offset in if let view { scroll(view, to: offset) } }
        )
    }

    static func webView(_ view: WKWebView) -> Self {
        Self(
            interactionView: { [weak view] in view?.scrollView },
            snapshot: { [weak view] in view.flatMap { scrollSnapshot($0.scrollView) } },
            setOffset: { [weak view] offset in if let view { scroll(view.scrollView, to: offset) } }
        )
    }

    private static func scrollSnapshot(_ view: UIScrollView) -> Snapshot? {
        guard view.window != nil, view.bounds.height > 0 else { return nil }
        let minimum = -view.adjustedContentInset.top
        return Snapshot(
            offset: view.contentOffset.y, minimum: minimum,
            maximum: max(minimum, view.contentSize.height - view.bounds.height + view.adjustedContentInset.bottom),
            isInteracting: isInteracting(view)
        )
    }

    private static func isInteracting(_ view: UIScrollView) -> Bool {
        view.isTracking || view.isDragging || view.isDecelerating || view.isZooming
    }

    private static func scroll(_ view: UIScrollView, to offset: CGFloat) {
        view.setContentOffset(CGPoint(x: view.contentOffset.x, y: offset), animated: false)
    }
}

@MainActor
@Observable
final class SmoothAutoScrollController {
    static let speedStep = 10.0
    static let speedRange = ViewerSettings.AutoScroll.pointsPerSecondRange

    private(set) var isActive = false
    private(set) var isPaused = false
    private(set) var pointsPerSecond = ViewerSettings.AutoScroll.defaultPointsPerSecond
    private(set) var attachmentID: UUID?
    var isAttached: Bool { attachmentID != nil }

    @ObservationIgnored private var target: SmoothAutoScrollTarget?
    @ObservationIgnored private var displayLink: CADisplayLink?
    @ObservationIgnored private var touchProbe: TouchProbe?
    @ObservationIgnored private var lastTimestamp: CFTimeInterval?
    @ObservationIgnored private var remainder: CGFloat = 0
    @ObservationIgnored private var frameRateCap: Float?
    @ObservationIgnored private var suspended = false
    @ObservationIgnored private var onEnd: (@MainActor () -> Void)?
    @ObservationIgnored private var dwelling = false
    @ObservationIgnored private var dwellTask: Task<Void, Never>?
    @ObservationIgnored private var dwellStart: (time: ContinuousClock.Instant, offset: CGFloat)?
    @ObservationIgnored private var dwellGeneration = 0
    @ObservationIgnored private var runID = 0
    @ObservationIgnored private var bridgeRun: SmoothAutoScrollTarget.Run?
    private static let dwellRecheck = Duration.milliseconds(250)

    @discardableResult
    func attach(_ target: SmoothAutoScrollTarget) -> UUID {
        stop()
        let id = UUID()
        self.target = target
        attachmentID = id
        return id
    }

    @discardableResult
    func attach(to scrollView: UIScrollView) -> UUID { attach(.scrollView(scrollView)) }

    func detach(_ id: UUID) {
        guard id == attachmentID else { return }
        stop()
        target = nil
        attachmentID = nil
    }

    @discardableResult
    func start(pointsPerSecond: Double, onEnd: (@MainActor () -> Void)? = nil) -> Bool {
        guard !suspended, !ReaderPowerPolicy.shared.critical, let target,
              let state = target.snapshot(), state.offset < state.maximum else { return false }
        setSpeed(pointsPerSecond)
        self.onEnd = onEnd
        isActive = true
        isPaused = false
        runID &+= 1
        refreshDriver()
        return true
    }

    func setSpeed(_ speed: Double) {
        let rescheduled = dwelling && dwellStart != nil
        if rescheduled { commitDwell() }
        pointsPerSecond = ViewerSettings.AutoScroll(pointsPerSecond: speed).pointsPerSecond
        if rescheduled { scheduleDwell() }
        if bridgeRun != nil { updateBridgeRun() }
    }

    func bridgeRunDidEnd(_ id: Int) {
        guard isActive, bridgeRun?.id == id else { return }
        finishAtEnd()
    }

    func togglePause() {
        guard isActive else { return }
        isPaused.toggle()
        refreshDriver()
    }

    func setSuspended(_ suspended: Bool) {
        guard self.suspended != suspended else { return }
        self.suspended = suspended
        refreshDriver()
    }

    func stop() {
        isActive = false
        isPaused = false
        onEnd = nil
        removeDriver()
    }

    private func finishAtEnd() {
        let completion = onEnd
        stop()
        completion?()
    }

    private func refreshDriver() {
        if isActive, ReaderPowerPolicy.shared.critical { stop(); return }
        guard isActive, !isPaused, !suspended else { removeDriver(); return }
        if target?.drive != nil {
            installTouchProbe()
            updateBridgeRun()
            return
        }
        if target?.dwells == true {
            guard !dwelling else { return }
            dwelling = true
            installTouchProbe()
            target?.observeMaximum?({ [weak self] in self?.dwellMaximumChanged() })
            scheduleDwell()
            return
        }
        guard displayLink == nil else { return }
        installTouchProbe()
        let proxy = DisplayLinkTarget(controller: self)
        let link = CADisplayLink(target: proxy, selector: #selector(DisplayLinkTarget.tick(_:)))
        displayLink = link
        updateFrameRate(link, screen: target?.interactionView()?.window?.screen, reduced: ReaderPowerPolicy.shared.reduced)
        link.add(to: .main, forMode: .common)
    }

    private func installTouchProbe() {
        guard touchProbe == nil, let view = target?.interactionView() else { return }
        let probe = TouchProbe(target: nil, action: nil)
        probe.cancelsTouchesInView = false
        probe.delaysTouchesBegan = false
        probe.delaysTouchesEnded = false
        probe.onTouchChange = { [weak self] touching in
            guard let self else { return }
            if target?.drive != nil {
                updateBridgeRun()
                return
            }
            guard dwelling else { return }
            if touching {
                commitDwell()
                cancelDwellWait()
            } else {
                scheduleDwell()
            }
        }
        view.addGestureRecognizer(probe)
        touchProbe = probe
    }

    private func removeDriver() {
        displayLink?.invalidate()
        displayLink = nil
        commitDwell()
        cancelDwellWait()
        if dwelling { target?.observeMaximum?(nil) }
        dwelling = false
        if let probe = touchProbe { probe.view?.removeGestureRecognizer(probe) }
        touchProbe = nil
        frameRateCap = nil
        resetMotion()
        if bridgeRun != nil {
            bridgeRun = nil
            target?.drive?(nil)
        }
    }

    private func updateBridgeRun() {
        guard let target, let drive = target.drive else { return }
        cancelDwellWait()
        var next: SmoothAutoScrollTarget.Run?
        if isActive, !isPaused, !suspended, touchProbe?.isTouching != true {
            guard let state = target.snapshot() else { stop(); return }
            if state.isInteracting {
                wait(Self.dwellRecheck) { $0.updateBridgeRun() }
            } else {
                next = SmoothAutoScrollTarget.Run(id: runID, pointsPerSecond: pointsPerSecond)
            }
        }
        guard next != bridgeRun else { return }
        bridgeRun = next
        drive(next)
    }

    private func resetMotion() {
        lastTimestamp = nil
        remainder = 0
    }

    private func scheduleDwell() {
        cancelDwellWait()
        dwellStart = nil
        guard dwelling else { return }
        guard let target, let state = target.snapshot() else { stop(); return }
        if touchProbe?.isTouching == true { return }
        if state.isInteracting {
            wait(Self.dwellRecheck) { $0.scheduleDwell() }
            return
        }
        let offset = max(state.minimum, state.offset)
        let remaining = state.maximum - offset
        guard remaining > 0 else { finishAtEnd(); return }
        dwellStart = (ContinuousClock.now, offset)
        wait(.seconds(Double(remaining) / max(pointsPerSecond, 1))) { $0.finishDwell() }
    }

    private func wait(_ duration: Duration, then: @escaping @MainActor (SmoothAutoScrollController) -> Void) {
        dwellGeneration &+= 1
        let generation = dwellGeneration
        dwellTask = Task { [weak self] in
            do { try await Task.sleep(for: duration) } catch { return }
            guard !Task.isCancelled, let self, dwellGeneration == generation else { return }
            dwellTask = nil
            then(self)
        }
    }

    private func cancelDwellWait() {
        dwellGeneration &+= 1
        dwellTask?.cancel()
        dwellTask = nil
    }

    private func dwellMaximumChanged() {
        guard dwelling, dwellStart != nil else { return }
        commitDwell()
        scheduleDwell()
    }

    private func finishDwell() {
        guard dwelling else { return }
        guard !ReaderPowerPolicy.shared.critical, let target, target.snapshot() != nil else { stop(); return }
        commitDwell()
        guard let state = target.snapshot(), !state.isInteracting, touchProbe?.isTouching != true,
              state.offset >= state.maximum - 0.5 else {
            scheduleDwell()
            return
        }
        target.setOffset(state.maximum)
        finishAtEnd()
    }

    private func commitDwell() {
        guard let start = dwellStart else { return }
        dwellStart = nil
        guard let target, let state = target.snapshot() else { return }
        let elapsed = start.time.duration(to: .now)
        let seconds = Double(elapsed.components.seconds) + Double(elapsed.components.attoseconds) / 1e18
        target.setOffset(min(start.offset + CGFloat(max(0, seconds) * pointsPerSecond), state.maximum))
    }

    private func updateFrameRate(_ link: CADisplayLink, screen: UIScreen?, reduced: Bool) {
        let cap: Float = reduced ? 30 : Float(min(60, screen?.maximumFramesPerSecond ?? 60))
        guard cap != frameRateCap else { return }
        frameRateCap = cap
        link.preferredFrameRateRange = CAFrameRateRange(minimum: min(30, cap), maximum: cap, preferred: cap)
    }

    private func tick(_ link: CADisplayLink) {
        guard link === displayLink else { return }
        let power = ReaderPowerPolicy.shared
        guard !power.critical, let target, let state = target.snapshot() else { stop(); return }
        let screen = target.interactionView()?.window?.screen
        updateFrameRate(link, screen: screen, reduced: power.reduced)
        guard !state.isInteracting, touchProbe?.isTouching != true else { resetMotion(); return }
        let offset = max(state.minimum, state.offset)
        guard offset < state.maximum else { finishAtEnd(); return }

        let timestamp = link.targetTimestamp
        let delta = lastTimestamp.map { timestamp - $0 } ?? 0
        lastTimestamp = timestamp
        remainder += CGFloat(min(max(delta, 0), 0.05) * pointsPerSecond)
        let remaining = state.maximum - offset
        if remainder >= remaining {
            target.setOffset(state.maximum)
            if link === displayLink { finishAtEnd() }
            return
        }
        let scale = screen?.scale ?? 1
        let step = (remainder * scale).rounded(.down) / scale
        guard step > 0 else { return }
        remainder -= step
        target.setOffset(offset + step)
    }

    @MainActor
    private final class DisplayLinkTarget: NSObject {
        weak var controller: SmoothAutoScrollController?
        init(controller: SmoothAutoScrollController) { self.controller = controller }

        @objc func tick(_ link: CADisplayLink) {
            // This selector is installed exclusively on RunLoop.main.
            if let controller { controller.tick(link) } else { link.invalidate() }
        }
    }

    private final class TouchProbe: UIGestureRecognizer {
        private var contacts: Set<ObjectIdentifier> = []
        var isTouching: Bool { !contacts.isEmpty }
        var onTouchChange: (@MainActor (Bool) -> Void)?

        override func canPrevent(_ preventedGestureRecognizer: UIGestureRecognizer) -> Bool { false }
        override func canBePrevented(by preventingGestureRecognizer: UIGestureRecognizer) -> Bool { false }

        override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent) {
            let wasTouching = isTouching
            contacts.formUnion(touches.map { ObjectIdentifier($0) })
            if !wasTouching, isTouching { onTouchChange?(true) }
        }

        override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent) { remove(touches) }
        override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent) { remove(touches) }

        override func reset() {
            super.reset()
            let wasTouching = isTouching
            contacts.removeAll(keepingCapacity: true)
            if wasTouching { onTouchChange?(false) }
        }

        private func remove(_ touches: Set<UITouch>) {
            let wasTouching = isTouching
            contacts.subtract(touches.map { ObjectIdentifier($0) })
            if wasTouching, !isTouching { onTouchChange?(false) }
            if contacts.isEmpty { state = .failed }
        }
    }
}

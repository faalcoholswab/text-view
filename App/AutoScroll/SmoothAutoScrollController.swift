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

    let interactionView: @MainActor () -> UIView?
    let snapshot: @MainActor () -> Snapshot?
    let setOffset: @MainActor (CGFloat) -> Void
    /// Nothing on screen moves with the offset: it only measures a dwell (a page shown until the
    /// offset would reach `maximum`). Such a target waits on a deadline, not on display frames.
    var dwells = false
    /// For a dwell target: installs (nil: removes) the handler to call when `maximum` changes
    /// (the page is resized), so the wait is measured again against it.
    var observeMaximum: (@MainActor ((@MainActor () -> Void)?) -> Void)?

    static func scrollView(_ view: UIScrollView) -> Self {
        Self(
            interactionView: { [weak view] in view },
            snapshot: { [weak view] in view.flatMap { scrollSnapshot($0) } },
            setOffset: { [weak view] offset in if let view { scroll(view, to: offset) } }
        )
    }

    /// Resolves WebKit's surface on each use without retaining the web view or assigning its delegate.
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
            isInteracting: view.isTracking || view.isDragging || view.isDecelerating || view.isZooming
        )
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
    /// A dwell target's running wait, and when and from which offset it started counting.
    @ObservationIgnored private var dwelling = false
    @ObservationIgnored private var dwellTask: Task<Void, Never>?
    @ObservationIgnored private var dwellStart: (time: ContinuousClock.Instant, offset: CGFloat)?
    /// Identifies the current wait: a wait that was replaced or cancelled after its sleep ended
    /// but before it ran again does nothing.
    @ObservationIgnored private var dwellGeneration = 0
    private static let dwellRecheck = Duration.milliseconds(250)

    /// A lease prevents teardown of an old coordinator from detaching its replacement.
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
        refreshDriver()
        return true
    }

    func setSpeed(_ speed: Double) {
        // A running dwell keeps the progress made at the old speed and waits out the rest at the new one.
        let rescheduled = dwelling && dwellStart != nil
        if rescheduled { commitDwell() }
        pointsPerSecond = ViewerSettings.AutoScroll(pointsPerSecond: speed).pointsPerSecond
        if rescheduled { scheduleDwell() }
    }

    func togglePause() {
        guard isActive else { return }
        isPaused.toggle()
        refreshDriver()
    }

    /// For temporary UI obstructions (sheets, inactive scene, a zoomed page). Does not override user pause.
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
        // A finger resting on a dwelling page holds the dwell; lifting it continues the wait.
        probe.onTouchChange = { [weak self] touching in
            guard let self, dwelling else { return }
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
    }

    private func resetMotion() {
        lastTimestamp = nil
        remainder = 0
    }

    // MARK: Dwell

    /// Waits until the dwell target's offset would reach its maximum at the current speed.
    private func scheduleDwell() {
        cancelDwellWait()
        dwellStart = nil
        guard dwelling else { return }
        guard let target, let state = target.snapshot() else { stop(); return }
        // A resting finger holds the dwell until it lifts (`onTouchChange`).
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

    /// Runs `then` after `duration`, unless this wait is cancelled or replaced first.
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

    /// The page was resized: the progress made so far is kept and the rest is waited out against
    /// the new maximum.
    private func dwellMaximumChanged() {
        guard dwelling, dwellStart != nil else { return }
        commitDwell()
        scheduleDwell()
    }

    private func finishDwell() {
        guard dwelling else { return }
        guard !ReaderPowerPolicy.shared.critical, let target, target.snapshot() != nil else { stop(); return }
        commitDwell()
        // Held by an interaction, or a page that grew since the wait began: wait out the rest.
        guard let state = target.snapshot(), !state.isInteracting, touchProbe?.isTouching != true,
              state.offset >= state.maximum - 0.5 else {
            scheduleDwell()
            return
        }
        target.setOffset(state.maximum)
        finishAtEnd()
    }

    /// Records the dwell progress made so far, so a pause, a touch or a speed change resumes it.
    private func commitDwell() {
        guard let start = dwellStart else { return }
        dwellStart = nil
        guard let target, let state = target.snapshot() else { return }
        let elapsed = start.time.duration(to: .now)
        let seconds = Double(elapsed.components.seconds) + Double(elapsed.components.attoseconds) / 1e18
        target.setOffset(min(start.offset + CGFloat(max(0, seconds) * pointsPerSecond), state.maximum))
    }

    /// Real scrolling runs at most at 60 Hz (30 Hz when the device is hot or in Low Power Mode):
    /// reading speeds move a few points per second, which higher rates do not make smoother.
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
        // Cap the catch-up after a main-thread hitch; scrolling must not jump ahead visibly.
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

    /// Observes even a stationary finger, without participating in scroll/pinch recognition.
    private final class TouchProbe: UIGestureRecognizer {
        private var contacts: Set<ObjectIdentifier> = []
        var isTouching: Bool { !contacts.isEmpty }
        /// Called when the first finger lands (true) and when the last one lifts (false).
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

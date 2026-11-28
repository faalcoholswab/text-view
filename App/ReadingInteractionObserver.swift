import SwiftUI
import UIKit.UIGestureRecognizerSubclass

/// The attaching view is not hit-testable; its recognizer watches the whole window, including
/// full-screen covers and UIKit/WebKit content, without winning or delaying a gesture.
@MainActor
struct ReadingInteractionObserver: UIViewRepresentable {
    let onInteraction: () -> Void

    func makeUIView(context: Context) -> WindowProbe { WindowProbe() }

    func updateUIView(_ view: WindowProbe, context: Context) {
        view.recognizer.onInteraction = onInteraction
        view.pointerScroll.onInteraction = onInteraction
    }

    static func dismantleUIView(_ view: WindowProbe, coordinator: ()) {
        view.installRecognizers(in: nil)
        view.recognizer.onInteraction = nil
        view.pointerScroll.onInteraction = nil
    }

    static func noteKeyboardInteraction(in window: UIWindow?) {
        let observer = window?.gestureRecognizers?.first { $0 is InteractionRecognizer } as? InteractionRecognizer
        observer?.onInteraction?()
    }

    final class WindowProbe: UIView {
        let recognizer = InteractionRecognizer()
        let pointerScroll = PointerScrollRecognizer(target: nil, action: nil)

        init() {
            super.init(frame: .zero)
            isUserInteractionEnabled = false
            let presses: [UIPress.PressType] = [.select, .leftArrow, .rightArrow, .upArrow, .downArrow]
            recognizer.allowedPressTypes = presses.map { NSNumber(value: $0.rawValue) }
            pointerScroll.allowedScrollTypesMask = .all
            pointerScroll.allowedTouchTypes = []
            pointerScroll.delegate = pointerScroll
            pointerScroll.addTarget(pointerScroll, action: #selector(PointerScrollRecognizer.didScroll))
            for gesture in [recognizer as UIGestureRecognizer, pointerScroll] {
                gesture.cancelsTouchesInView = false
                gesture.delaysTouchesBegan = false
                gesture.delaysTouchesEnded = false
            }
        }

        required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

        override func didMoveToWindow() {
            super.didMoveToWindow()
            installRecognizers(in: window)
        }

        func installRecognizers(in window: UIWindow?) {
            for gesture in [recognizer as UIGestureRecognizer, pointerScroll] where gesture.view !== window {
                gesture.view?.removeGestureRecognizer(gesture)
                window?.addGestureRecognizer(gesture)
            }
        }
    }

    final class PointerScrollRecognizer: UIPanGestureRecognizer, UIGestureRecognizerDelegate {
        var onInteraction: (() -> Void)?

        override func canPrevent(_ preventedGestureRecognizer: UIGestureRecognizer) -> Bool { false }
        override func canBePrevented(by preventingGestureRecognizer: UIGestureRecognizer) -> Bool { false }

        func gestureRecognizer(
            _ gestureRecognizer: UIGestureRecognizer, shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer
        ) -> Bool { true }

        @objc func didScroll() {
            if state == .began || state == .changed { onInteraction?() }
        }
    }

    final class InteractionRecognizer: UIGestureRecognizer {
        var onInteraction: (() -> Void)?

        override func canPrevent(_ preventedGestureRecognizer: UIGestureRecognizer) -> Bool { false }
        override func canBePrevented(by preventingGestureRecognizer: UIGestureRecognizer) -> Bool { false }

        override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent) { onInteraction?() }
        override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent) { onInteraction?() }

        override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent) {
            onInteraction?()
            if numberOfTouches <= touches.count { state = .failed }
        }

        override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent) { state = .failed }

        override func pressesBegan(_ presses: Set<UIPress>, with event: UIPressesEvent) { onInteraction?() }
        override func pressesEnded(_ presses: Set<UIPress>, with event: UIPressesEvent) { state = .failed }
        override func pressesCancelled(_ presses: Set<UIPress>, with event: UIPressesEvent) { state = .failed }
    }
}

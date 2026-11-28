import SwiftUI
import UIKit

/// Place inside the content of a SwiftUI ScrollView, not on the ScrollView's outside.
@MainActor
struct SmoothAutoScrollAttachment: UIViewRepresentable {
    let controller: SmoothAutoScrollController

    func makeUIView(context: Context) -> Probe { Probe(controller: controller) }
    func updateUIView(_ view: Probe, context: Context) {}
    static func dismantleUIView(_ view: Probe, coordinator: ()) { view.disconnect() }

    final class Probe: UIView {
        private weak var controller: SmoothAutoScrollController?
        private weak var scrollView: UIScrollView?
        private var lease: UUID?
        private var refreshTask: Task<Void, Never>?

        init(controller: SmoothAutoScrollController) {
            self.controller = controller
            super.init(frame: .zero)
            isUserInteractionEnabled = false
            isAccessibilityElement = false
        }

        required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

        override func didMoveToWindow() {
            super.didMoveToWindow()
            scheduleRefresh()
        }

        override func didMoveToSuperview() {
            super.didMoveToSuperview()
            scheduleRefresh()
        }

        private func scheduleRefresh() {
            refreshTask?.cancel()
            // Don't publish an Observation change during SwiftUI view reconciliation.
            refreshTask = Task { [weak self] in
                guard let self, !Task.isCancelled else { return }
                var ancestor = window == nil ? nil : superview
                while let candidate = ancestor, !(candidate is UIScrollView) { ancestor = candidate.superview }
                let next = ancestor as? UIScrollView
                guard next !== scrollView || (next == nil && lease != nil) else { return }
                if let lease { controller?.detach(lease) }
                scrollView = next
                lease = next.flatMap { self.controller?.attach(to: $0) }
            }
        }

        func disconnect() {
            refreshTask?.cancel()
            if let lease, let controller {
                // A replacement may already be mounted when this teardown runs.
                Task { controller.detach(lease) }
            }
            controller = nil
            scrollView = nil
            lease = nil
        }
    }
}

import CoreGraphics
import MonetizationKit
import ReaderAIKit
import SwiftUI

extension View {
    /// Zooms a viewport-sized page view onto `panel` (normalized to the drawn image), keeping the
    /// aspect ratio with `padding` around it; nil shows the whole page. Apply to the view whose
    /// bounds are the viewport, before clipping it.
    func comicPanelZoom(_ panel: AIRect?, imageFrame: CGRect, viewport: CGSize, padding: CGFloat = 12) -> some View {
        modifier(ComicPanelZoomModifier(transform: panel.map {
            ComicZoomTransform.focusing(
                on: $0,
                imageFrame: AIRect(x: imageFrame.minX, y: imageFrame.minY, width: imageFrame.width, height: imageFrame.height),
                viewport: AISize(width: viewport.width, height: viewport.height), padding: padding
            )
        } ?? .identity))
    }
}

private struct ComicPanelZoomModifier: ViewModifier {
    let transform: ComicZoomTransform
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func body(content: Content) -> some View {
        content
            .scaleEffect(transform.scale, anchor: .topLeading)
            .offset(x: transform.translation.x, y: transform.translation.y)
            .animation(reduceMotion ? nil : .easeInOut(duration: 0.3), value: transform)
    }
}

/// The comic menu toggle for panel-by-panel reading.
@MainActor
struct ComicPanelZoomAction {
    let model: ComicViewerViewModel
    let pro: ProGate
    let interacted: () -> Void

    var menuAction: ReaderMenuAction {
        let enable = !model.isPanelZoomEnabled
        return ReaderMenuAction(
            title: enable ? String(localized: "한 컷씩 확대 시작") : String(localized: "한 컷씩 확대 종료"),
            systemImage: enable ? "rectangle.split.2x2" : "rectangle.split.2x2.fill",
            isEnabled: model.supportsPanelZoom, isLocked: enable && pro.isLocked(.comicPanelZoom),
            hint: String(localized: "탭이나 넘김 키로 컷을 읽는 순서대로 하나씩 확대해요. 마지막 컷 다음에는 쪽을 넘겨요.")
        ) {
            interacted()
            guard enable else {
                model.setPanelZoomEnabled(false)
                return
            }
            guard model.supportsPanelZoom, !model.isPanelZoomEnabled else { return }
            pro.run(.comicPanelZoom) {
                model.setPanelZoomEnabled(true)
            }
        }
    }
}

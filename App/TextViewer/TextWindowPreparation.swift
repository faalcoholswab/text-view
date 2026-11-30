import Foundation
import SwiftUI
import TextEngine
import UIKit

/// How a page view shown now would lay a window out (`TextLayoutProbe`): the next window is
/// prepared for it before it appears.
struct TextWindowLayout: @unchecked Sendable {
    let typesetting: TextPageTypesetting
    /// A horizontal scrolling view, which lays out the whole window; otherwise pages are cut.
    let scrolls: Bool
    let color: UIColor

    /// What `TextViewport` (horizontal) or `VerticalTextPageView` of `size` lays a window out with,
    /// computed by the same functions those views use.
    @MainActor
    static func predicted(
        style: TextViewportStyle, vertical: Bool, size: CGSize, obstructions: TextPageObstructions
    ) -> TextWindowLayout {
        // The bars that stay up while paging; both page views keep their pages clear of them.
        let retained = obstructions.chromeVisible && (obstructions.chromePinned || obstructions.speechActive)
        let top = retained ? obstructions.shownTop : 0
        let bottom = retained ? max(obstructions.speech, obstructions.shownBottom) : obstructions.speech
        if vertical {
            let area = VerticalTextPageView.textRects(style, size: size, top: top, bottom: bottom)[0].size
            return TextWindowLayout(
                typesetting: TextPageTypesetting(style: style, vertical: true, pageSize: area), scrolls: false,
                color: style.text
            )
        }
        let insets = TextViewport.columnInsets(style, width: size.width, top: style.paged ? top : 0).insets
        let area = TextViewport.textArea(insets: insets, size: size, bottom: bottom)
        return TextWindowLayout(
            typesetting: TextPageTypesetting(
                style: style, vertical: false, pageSize: style.paged ? area : CGSize(width: area.width, height: 0)
            ),
            scrolls: !style.paged, color: style.text
        )
    }
}

/// What the reader's bars cover of the text view, as its page view gets them.
struct TextPageObstructions: Equatable {
    let speechActive: Bool
    let speech: CGFloat
    let shownBottom: CGFloat
    let shownTop: CGFloat
    let chromeVisible: Bool
    let chromePinned: Bool
}

/// An empty view framed like the text view, there before the first window and across reading
/// mode and writing direction changes. It reports the layout a window shown now would get.
final class TextLayoutProbe: UIView {
    struct Inputs: Equatable {
        let style: TextViewportStyle
        let vertical: Bool
        let obstructions: TextPageObstructions
    }
    private struct Reported: Equatable {
        let inputs: Inputs
        let size: CGSize
    }

    var onLayout: ((TextWindowLayout) -> Void)?
    private var inputs: Inputs?
    private var reported: Reported?

    init() {
        super.init(frame: .zero)
        isUserInteractionEnabled = false
        isAccessibilityElement = false
        backgroundColor = .clear
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func update(_ inputs: Inputs) {
        self.inputs = inputs
        report()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        report()
    }

    private func report() {
        guard let inputs, bounds.width > 0, bounds.height > 0 else { return }
        let next = Reported(inputs: inputs, size: bounds.size)
        guard next != reported else { return }
        reported = next
        onLayout?(TextWindowLayout.predicted(
            style: inputs.style, vertical: inputs.vertical, size: bounds.size, obstructions: inputs.obstructions
        ))
    }
}

@MainActor
struct TextLayoutProbeRepresentable: UIViewRepresentable {
    let style: TextViewportStyle
    let vertical: Bool
    let obstructions: TextPageObstructions
    let onLayout: (TextWindowLayout) -> Void

    func makeUIView(context: Context) -> TextLayoutProbe { TextLayoutProbe() }

    func updateUIView(_ view: TextLayoutProbe, context: Context) {
        view.onLayout = onLayout
        view.update(TextLayoutProbe.Inputs(style: style, vertical: vertical, obstructions: obstructions))
    }
}

/// A window's typesetting done off the main thread before its view appears. Its view checks it
/// against its own typesetting and does the work itself when they differ.
struct TextPreparedWindow: Sendable {
    let pages: TextPreparedPages?
    let scroll: TextPreparedScroll?

    /// Typesets `document` for `layout` on the calling thread when the layout is for the cutter
    /// and reading mode the window opens with; nil when there is nothing to prepare (also an
    /// indexed window, whose pages are known).
    static func make(
        _ document: TextViewerDocument, opening: TextOpening, layout: TextWindowLayout, scrolling: Bool,
        vertical: Bool
    ) throws -> TextPreparedWindow? {
        guard layout.typesetting.vertical == vertical, layout.scrolls == scrolling else { return nil }
        if layout.scrolls {
            return TextPreparedWindow(
                pages: nil, scroll: try TextPreparedScroll(document, typesetting: layout.typesetting, color: layout.color)
            )
        }
        if let exact = document.exactPages, exact.typesetting == layout.typesetting.key, !exact.ranges.isEmpty {
            return nil
        }
        return TextPreparedWindow(
            pages: try TextWindowPager.precut(document, typesetting: layout.typesetting, opening: opening), scroll: nil
        )
    }
}

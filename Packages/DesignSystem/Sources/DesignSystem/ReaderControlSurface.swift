#if canImport(SwiftUI)
import SwiftUI

public extension View {
    /// A system control surface for temporary controls that float over a page.
    func readerControlSurface<S: InsettableShape>(in shape: S) -> some View {
        modifier(ReaderControlSurface(shape: shape))
    }
}

private struct ReaderControlSurface<S: InsettableShape>: ViewModifier {
    let shape: S
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.displayScale) private var displayScale

    func body(content: Content) -> some View {
        if reduceTransparency || contrast == .increased {
            content.background(.background, in: shape)
                .overlay { shape.strokeBorder(.primary.opacity(0.4)).allowsHitTesting(false) }
        } else {
            #if os(iOS) && compiler(>=6.2)
            if #available(iOS 26, *) {
                content.glassEffect(.regular, in: shape)
            } else {
                material(content)
            }
            #else
            material(content)
            #endif
        }
    }

    private func material(_ content: Content) -> some View {
        content.background(.regularMaterial, in: shape)
            .overlay {
                shape.strokeBorder(.primary.opacity(0.14), lineWidth: 1 / max(1, displayScale))
                    .allowsHitTesting(false)
            }
            .shadow(color: .black.opacity(0.10), radius: 8, y: 3)
    }
}
#endif

import CoreGraphics
import SwiftUI

struct AutoScrollEdgeFadeModifier: ViewModifier {
    let isActive: Bool
    var fadeHeight: CGFloat = 28

    func body(content: Content) -> some View {
        if isActive && fadeHeight > 0 {
            content.mask {
                GeometryReader { geometry in
                    let height = min(fadeHeight, geometry.size.height / 2)
                    let edge = Color.black.opacity(0.25)
                    VStack(spacing: 0) {
                        LinearGradient(colors: [edge, .black], startPoint: .top, endPoint: .bottom)
                            .frame(height: height)
                        Color.black.frame(maxHeight: .infinity)
                        LinearGradient(colors: [.black, edge], startPoint: .top, endPoint: .bottom)
                            .frame(height: height)
                    }
                }
            }
        } else {
            content
        }
    }
}

extension View {
    func autoScrollEdgeFade(isActive: Bool, fadeHeight: CGFloat = 28) -> some View {
        modifier(AutoScrollEdgeFadeModifier(isActive: isActive, fadeHeight: fadeHeight))
    }
}

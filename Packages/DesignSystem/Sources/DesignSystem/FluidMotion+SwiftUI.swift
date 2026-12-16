#if canImport(SwiftUI)
import SwiftUI

public extension FluidMotion {
    static var interactive: Animation {
        .interactiveSpring(response: 0.15, dampingFraction: 0.86, blendDuration: 0.25)
    }

    static var snappy: Animation {
        .spring(response: 0.3, dampingFraction: 1)
    }

    static var smooth: Animation {
        .spring(response: 0.4, dampingFraction: 1)
    }

    static var bouncy: Animation {
        .spring(response: 0.4, dampingFraction: 0.8)
    }

    static var press: Animation {
        .spring(response: 0.12, dampingFraction: 1)
    }

    static var reducedFade: Animation {
        .easeInOut(duration: 0.15)
    }

    static func motion(_ animation: Animation, reduceMotion: Bool) -> Animation? {
        reduceMotion ? nil : animation
    }

    static func fade(_ animation: Animation, reduceMotion: Bool) -> Animation {
        reduceMotion ? reducedFade : animation
    }

    static func edgeTransition(_ edge: Edge, reduceMotion: Bool) -> AnyTransition {
        reduceMotion ? .opacity : .move(edge: edge).combined(with: .opacity)
    }

    static func materialize(anchor: UnitPoint, reduceMotion: Bool) -> AnyTransition {
        reduceMotion ? .opacity : .scale(scale: 0.94, anchor: anchor).combined(with: .opacity)
    }
}

public struct FluidPressButtonStyle: ButtonStyle {
    private let pressedScale: CGFloat
    private let pressedOpacity: Double

    public init(pressedScale: CGFloat = 0.97, pressedOpacity: Double = 0.85) {
        self.pressedScale = pressedScale
        self.pressedOpacity = pressedOpacity
    }

    public func makeBody(configuration: Configuration) -> some View {
        FluidPressButtonBody(configuration: configuration, pressedScale: pressedScale, pressedOpacity: pressedOpacity)
    }
}

private struct FluidPressButtonBody: View {
    let configuration: ButtonStyleConfiguration
    let pressedScale: CGFloat
    let pressedOpacity: Double
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        configuration.label
            .scaleEffect(configuration.isPressed && !reduceMotion ? pressedScale : 1)
            .opacity(configuration.isPressed ? pressedOpacity : 1)
            .animation(
                configuration.isPressed
                    ? FluidMotion.press
                    : FluidMotion.fade(FluidMotion.snappy, reduceMotion: reduceMotion),
                value: configuration.isPressed
            )
    }
}
#endif

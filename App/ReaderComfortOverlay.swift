import CoreGraphics
import DesignSystem
import Foundation
import ReaderCore
import SwiftUI
import UIKit

struct ReaderComfortOverlay: View {
    let comfort: ViewerSettings.Comfort

    var body: some View {
        ZStack {
            Color(red: 1, green: 155.0 / 255.0, blue: 61.0 / 255.0)
                .opacity(comfort.warmthIntensity)
                .blendMode(.multiply)
            Color.black.opacity(comfort.extraDimOpacity)
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

struct ReaderFloatingMetricHUD: View {
    let systemImage: String
    let label: String

    var body: some View {
        HStack(spacing: ReadingSpacing.compact) {
            Image(systemName: systemImage)
                .accessibilityHidden(true)
            Text(verbatim: label)
                .monospacedDigit()
        }
        .font(.subheadline.weight(.semibold))
        .foregroundStyle(.primary)
        .padding(.horizontal, ReadingSpacing.gutter)
        .padding(.vertical, ReadingSpacing.item)
        .background(.regularMaterial, in: Capsule())
        .allowsHitTesting(false)
        .accessibilityElement(children: .combine)
    }
}

@MainActor
enum ReaderScreenBrightness {
    static var activeScreen: UIScreen? {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        let active = scenes.filter { $0.activationState == .foregroundActive }
        let inactive = scenes.filter { $0.activationState == .foregroundInactive }
        return (active.first { $0.keyWindow != nil } ?? active.first
            ?? inactive.first { $0.keyWindow != nil } ?? inactive.first)?.screen
    }
}

@MainActor
struct ReaderEdgeBrightnessGestureModifier: ViewModifier {
    @Binding var extraDimOpacity: Double
    let enabled: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @GestureState private var dragging = false
    @State private var session: DragSession?
    @State private var metric: Metric?
    @State private var containerSize: CGSize = .zero

    private enum DragSession {
        case ignored
        case adjusting(screen: UIScreen, brightness: Double, extraDim: Double)
    }

    private struct Metric {
        let image: String
        let label: String
    }

    init(extraDimOpacity: Binding<Double>, enabled: Bool) {
        _extraDimOpacity = extraDimOpacity
        self.enabled = enabled
    }

    func body(content: Content) -> some View {
        content
            .overlay(alignment: .top) {
                if enabled, let metric {
                    ReaderFloatingMetricHUD(systemImage: metric.image, label: metric.label)
                        .padding(ReadingSpacing.gutter)
                        .transition(FluidMotion.materialize(anchor: .top, reduceMotion: reduceMotion))
                }
            }
            .background {
                GeometryReader { geometry in
                    Color.clear
                        .onChange(of: geometry.size, initial: true) { _, size in containerSize = size }
                }
                .allowsHitTesting(false)
            }
            .simultaneousGesture(brightnessDrag, including: enabled ? .all : .subviews)
            .onChange(of: dragging) { _, active in if !active { endDrag() } }
            .onChange(of: enabled) { _, active in if !active { endDrag() } }
    }

    private var brightnessDrag: some Gesture {
        DragGesture(minimumDistance: 12)
            .updating($dragging) { _, dragging, _ in dragging = true }
            .onChanged { value in
                guard enabled else { return }
                let delta = value.translation
                if session == nil {
                    guard max(abs(delta.height), abs(delta.width)) > 12 else { return }
                    if abs(delta.height) > max(12, abs(delta.width) * 1.5),
                       EdgeSwipeBrightnessMath.isInLeftEdgeZone(x: Double(value.startLocation.x),
                                                               width: Double(containerSize.width),
                                                               edgeFraction: EdgeSwipeBrightnessMath.defaultEdgeFraction),
                       let screen = ReaderScreenBrightness.activeScreen {
                        session = .adjusting(screen: screen, brightness: Double(screen.brightness), extraDim: extraDimOpacity)
                    } else {
                        session = .ignored
                    }
                }
                guard case let .adjusting(screen, brightness, extraDim) = session else { return }
                let result = EdgeSwipeBrightnessMath.adjustedBrightness(
                    startBrightness: brightness, startExtraDim: extraDim, verticalDelta: Double(delta.height),
                    containerHeight: Double(containerSize.height)
                )
                if screen.brightness != CGFloat(result.brightness) { screen.brightness = CGFloat(result.brightness) }
                if extraDimOpacity != result.extraDim { extraDimOpacity = result.extraDim }
                let percent = (Double(abs(result.displayPercent)) / 100).formatted(.percent)
                let newMetric = result.extraDim > 0
                    ? Metric(image: "moon", label: String(localized: "야간 어둡게 \(percent)"))
                    : Metric(image: "sun.max", label: percent)
                if metric == nil {
                    withAnimation(FluidMotion.motion(FluidMotion.snappy, reduceMotion: reduceMotion)) { metric = newMetric }
                } else {
                    metric = newMetric
                }
            }
    }

    private func endDrag() {
        session = nil
        withAnimation(FluidMotion.motion(FluidMotion.snappy, reduceMotion: reduceMotion)) { metric = nil }
    }
}

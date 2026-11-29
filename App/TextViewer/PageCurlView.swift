import QuartzCore
import ReaderCore
import UIKit

/// The page a turn leaves, peeling away over the page that replaces it (`PageCurlGeometry`).
/// Its strips are render-server snapshots of the source as the screen shows it at capture, so a
/// turn during a running curl captures that curl and continues from it. One render-server
/// keyframe animation per strip runs the curl; the view removes itself when it lands.
@MainActor
final class PageCurlView: UIView {
    static let duration: CFTimeInterval = 0.42
    private static let animationKey = "pageCurl"
    private static let keyframeCount = 24

    private let geometry: PageCurlGeometry
    /// Left to right; subviews are added back to front.
    private var strips: [UIView] = []
    private var shades: [CALayer] = []
    private let shadow = CAGradientLayer()
    private let paper: UIColor

    /// Captures `source`'s bounds; nil while it has no size. `paper` backs the strips (the
    /// source may draw on a clear background) and tints the page's back.
    init?(capturing source: UIView, liftsRightEdge: Bool, paper: UIColor) {
        let rect = source.bounds
        guard rect.width > 0, rect.height > 0 else { return nil }
        geometry = PageCurlGeometry(
            width: Double(rect.width), stripCount: min(48, max(12, Int(rect.width / 20))), liftsRightEdge: liftsRightEdge
        )
        self.paper = paper
        super.init(frame: rect)
        isUserInteractionEnabled = false
        clipsToBounds = true
        var perspective = CATransform3DIdentity
        perspective.m34 = -1 / max(800, rect.width * 2)
        layer.sublayerTransform = perspective

        let shadowWidth = CGFloat(geometry.radius) * 1.2
        shadow.colors = [UIColor.black.withAlphaComponent(0.28).cgColor, UIColor.black.withAlphaComponent(0).cgColor]
        shadow.startPoint = CGPoint(x: liftsRightEdge ? 0 : 1, y: 0.5)
        shadow.endPoint = CGPoint(x: liftsRightEdge ? 1 : 0, y: 0.5)
        shadow.bounds = CGRect(x: 0, y: 0, width: shadowWidth, height: rect.height)
        shadow.anchorPoint = CGPoint(x: liftsRightEdge ? 0 : 1, y: 0.5)
        shadow.position = CGPoint(x: liftsRightEdge ? rect.width : 0, y: rect.height / 2)
        layer.addSublayer(shadow)

        strips = (0..<geometry.stripCount).map { index in
            let span = geometry.strip(index)
            let frame = CGRect(x: span.lowerBound, y: 0, width: span.upperBound - span.lowerBound, height: Double(rect.height))
            let strip = UIView(frame: frame)
            strip.backgroundColor = paper
            if let picture = source.resizableSnapshotView(
                from: frame.offsetBy(dx: rect.minX, dy: rect.minY), afterScreenUpdates: false, withCapInsets: .zero
            ) {
                picture.frame = strip.bounds
                strip.addSubview(picture)
            }
            let shade = CALayer()
            shade.frame = strip.bounds
            shade.backgroundColor = UIColor.black.cgColor
            shade.opacity = 0
            strip.layer.addSublayer(shade)
            shades.append(shade)
            strip.layer.anchorPoint = CGPoint(x: geometry.anchorX, y: 0.5)
            strip.layer.position = CGPoint(x: frame.minX + CGFloat(geometry.anchorX) * frame.width, y: frame.midY)
            return strip
        }
        for index in geometry.drawingOrder { addSubview(strips[index]) }
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    /// Peels the page away from where it lies now; `completion` runs once it has gone, unless it
    /// was removed before.
    func run(completion: @escaping @MainActor () -> Void) {
        let count = Self.keyframeCount
        let times = (0...count).map { NSNumber(value: Double($0) / Double(count)) }
        var transforms = Array(repeating: [NSValue](), count: strips.count)
        var opacities = Array(repeating: [Float](), count: strips.count)
        var colors = Array(repeating: [CGColor](), count: strips.count)
        var shadowX: [CGFloat] = []
        var shadowOpacity: [Float] = []
        for step in 0...count {
            let progress = Self.eased(Double(step) / Double(count))
            for (index, pose) in geometry.poses(progress: progress).enumerated() {
                transforms[index].append(NSValue(caTransform3D: Self.transform(pose)))
                // Light falls from the front: a strip darkens as it turns; its back shows paper.
                opacities[index].append(pose.showsBack ? 0.82 : Float(0.3 * (1 - cos(pose.angle))))
                colors[index].append(pose.showsBack ? paper.cgColor : UIColor.black.cgColor)
            }
            let reach = CGFloat(geometry.reach(progress: progress))
            shadowX.append(geometry.liftsRightEdge ? bounds.width - reach : reach)
            // The shadow fades as the page leaves, so none lingers on the arrived page.
            shadowOpacity.append(Float(min(1, (1 - progress) * 4)))
        }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        CATransaction.setCompletionBlock { [weak self] in
            MainActor.assumeIsolated {
                guard let self, self.superview != nil else { return }
                self.removeFromSuperview()
                completion()
            }
        }
        for (index, strip) in strips.enumerated() {
            strip.layer.transform = transforms[index].last?.caTransform3DValue ?? CATransform3DIdentity
            strip.layer.add(Self.keyframes("transform", transforms[index], times), forKey: Self.animationKey)
            shades[index].opacity = opacities[index].last ?? 0
            shades[index].add(Self.keyframes("opacity", opacities[index], times), forKey: Self.animationKey)
            shades[index].add(Self.keyframes("backgroundColor", colors[index], times), forKey: Self.animationKey + "Color")
        }
        shadow.position.x = shadowX.last ?? 0
        shadow.opacity = shadowOpacity.last ?? 0
        shadow.add(Self.keyframes("position.x", shadowX, times), forKey: Self.animationKey)
        shadow.add(Self.keyframes("opacity", shadowOpacity, times), forKey: Self.animationKey + "Opacity")
        CATransaction.commit()
    }

    private static func keyframes(_ keyPath: String, _ values: [Any], _ times: [NSNumber]) -> CAKeyframeAnimation {
        let animation = CAKeyframeAnimation(keyPath: keyPath)
        animation.values = values
        animation.keyTimes = times
        animation.duration = duration
        animation.calculationMode = .linear
        return animation
    }

    /// The layer transform of a pose: scaled along x, turned about the vertical axis, then moved.
    private static func transform(_ pose: PageCurlGeometry.StripPose) -> CATransform3D {
        var transform = CATransform3DMakeTranslation(CGFloat(pose.offset), 0, CGFloat(pose.depth))
        transform = CATransform3DRotate(transform, CGFloat(-pose.angle), 0, 1, 0)
        return CATransform3DScale(transform, CGFloat(pose.scale), 1, 1)
    }

    /// A quick lift that settles softly, like a page let go.
    private static func eased(_ t: Double) -> Double {
        let clamped = min(max(t, 0), 1)
        return 1 - pow(1 - clamped, 2.2)
    }
}

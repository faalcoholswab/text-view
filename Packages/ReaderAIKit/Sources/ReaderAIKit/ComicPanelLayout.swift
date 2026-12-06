import Foundation

public enum ComicPanelReadingDirection: String, Codable, Sendable, CaseIterable {
    case leftToRight, rightToLeft
}

// Detectors supply top-left normalized bounds and confidence on a 0…1 scale.
public struct ComicPanelCandidate: Hashable, Sendable {
    public var rect: AIRect
    public var confidence: Double

    public init(rect: AIRect, confidence: Double = 1) {
        self.rect = rect
        self.confidence = confidence
    }
}

public enum ComicPanelLayout {
    public struct Options: Equatable, Sendable {
        public var duplicateIoU: Double
        public var containment: Double
        public var minimumArea: Double
        public var pageFrameArea: Double
        // Skewed scans can overlap across gutters even when the printed panels are separate.
        public var gutterTolerance: Double

        public init(
            duplicateIoU: Double = 0.5, containment: Double = 0.85, minimumArea: Double = 0.01,
            pageFrameArea: Double = 0.9, gutterTolerance: Double = 0.2
        ) {
            self.duplicateIoU = duplicateIoU
            self.containment = containment
            self.minimumArea = minimumArea
            self.pageFrameArea = pageFrameArea
            self.gutterTolerance = gutterTolerance
        }

        public static let standard = Options()
    }

    public static func panels(
        from candidates: [ComicPanelCandidate], direction: ComicPanelReadingDirection, options: Options = .standard
    ) -> [AIRect] {
        ordered(deduplicated(candidates, options: options), direction: direction, gutterTolerance: options.gutterTolerance)
    }

    public static func deduplicated(_ candidates: [ComicPanelCandidate], options: Options = .standard) -> [AIRect] {
        var cleaned: [ComicPanelCandidate] = candidates.compactMap { candidate in
            guard let rect = candidate.rect.clampedToUnit(), rect.area >= options.minimumArea else { return nil }
            let confidence = candidate.confidence.isFinite ? candidate.confidence : 0
            return ComicPanelCandidate(rect: rect, confidence: confidence)
        }
        if cleaned.count > 1 {
            let inner = cleaned.filter { $0.rect.area < options.pageFrameArea }
            if !inner.isEmpty { cleaned = inner }
        }
        let panels = cleaned.filter { !isGroupingFrame($0.rect, among: cleaned, containment: options.containment) }
        let ranked = panels.sorted {
            if $0.rect.area != $1.rect.area { return $0.rect.area > $1.rect.area }
            if $0.confidence != $1.confidence { return $0.confidence > $1.confidence }
            if $0.rect.minY != $1.rect.minY { return $0.rect.minY < $1.rect.minY }
            return $0.rect.minX < $1.rect.minX
        }
        var kept: [AIRect] = []
        for candidate in ranked {
            let rect = candidate.rect
            let duplicate = kept.contains { other in
                rect.iou(other) >= options.duplicateIoU
                    || rect.containmentRatio(in: other) >= options.containment
                    || other.containmentRatio(in: rect) >= options.containment
            }
            if !duplicate { kept.append(rect) }
        }
        return kept
    }

    private static func isGroupingFrame(
        _ frame: AIRect, among candidates: [ComicPanelCandidate], containment: Double
    ) -> Bool {
        let children = candidates.filter {
            $0.rect != frame && $0.rect.area < frame.area && $0.rect.containmentRatio(in: frame) >= containment
        }
        guard children.count >= 2 else { return false }
        let coveredArea = children.reduce(0) { $0 + $1.rect.intersectionArea(frame) }
        return coveredArea >= frame.area * 0.5
    }

    public static func ordered(
        _ rects: [AIRect], direction: ComicPanelReadingDirection, gutterTolerance: Double = Options.standard.gutterTolerance
    ) -> [AIRect] {
        guard rects.count > 1 else { return rects }
        let rows = groups(rects, tolerance: gutterTolerance, axis: .vertical)
        if rows.count > 1 {
            return rows.flatMap { ordered($0, direction: direction, gutterTolerance: gutterTolerance) }
        }
        var columns = groups(rects, tolerance: gutterTolerance, axis: .horizontal)
        if columns.count > 1 {
            if direction == .rightToLeft { columns.reverse() }
            return columns.flatMap { ordered($0, direction: direction, gutterTolerance: gutterTolerance) }
        }
        return banded(rects, direction: direction)
    }

    private enum Axis {
        case horizontal, vertical

        func span(of rect: AIRect) -> (start: Double, end: Double) {
            switch self {
            case .horizontal: return (rect.minX, rect.maxX)
            case .vertical: return (rect.minY, rect.maxY)
            }
        }
    }

    private static func groups(_ rects: [AIRect], tolerance: Double, axis: Axis) -> [[AIRect]] {
        let sorted = rects.map { (span: axis.span(of: $0), rect: $0) }.sorted {
            if $0.span.start != $1.span.start { return $0.span.start < $1.span.start }
            return $0.span.end < $1.span.end
        }
        var result: [[AIRect]] = []
        var groupEnd = -Double.infinity
        var groupExtent = Double.infinity
        for (span, rect) in sorted {
            let extent = span.end - span.start
            let overlap = groupEnd - span.start
            if result.isEmpty || overlap > tolerance * min(extent, groupExtent) {
                if result.isEmpty {
                    result.append([rect])
                } else {
                    result[result.count - 1].append(rect)
                }
                groupEnd = max(groupEnd, span.end)
                groupExtent = min(groupExtent, extent)
            } else {
                result.append([rect])
                groupEnd = span.end
                groupExtent = extent
            }
        }
        return result
    }

    private static func banded(_ rects: [AIRect], direction: ComicPanelReadingDirection) -> [AIRect] {
        func precedesHorizontally(_ first: AIRect, _ second: AIRect) -> Bool {
            direction == .rightToLeft ? first.midX > second.midX : first.midX < second.midX
        }
        let sorted = rects.sorted {
            if $0.minY != $1.minY { return $0.minY < $1.minY }
            return precedesHorizontally($0, $1)
        }
        var rows: [[AIRect]] = []
        for rect in sorted {
            if let reference = rows.last?.first {
                let overlap = min(reference.maxY, rect.maxY) - max(reference.minY, rect.minY)
                if overlap >= 0.5 * min(reference.height, rect.height) {
                    rows[rows.count - 1].append(rect)
                    continue
                }
            }
            rows.append([rect])
        }
        return rows.flatMap { row in
            row.sorted {
                if $0.midX != $1.midX { return precedesHorizontally($0, $1) }
                return $0.minY < $1.minY
            }
        }
    }
}

public enum ComicPanelStep: Equatable, Sendable {
    case panel(Int)
    case leavePage(forward: Bool)

    public static func step(from current: Int?, count: Int, forward: Bool) -> ComicPanelStep {
        guard count > 0 else { return .leavePage(forward: forward) }
        guard let current, (0..<count).contains(current) else {
            return forward ? .panel(0) : .leavePage(forward: false)
        }
        let next = current + (forward ? 1 : -1)
        return (0..<count).contains(next) ? .panel(next) : .leavePage(forward: forward)
    }

    public static func entryPanel(count: Int, forward: Bool) -> Int? {
        guard count > 0 else { return nil }
        return forward ? 0 : count - 1
    }
}

public enum ComicMaskPanelExtractor {
    // Model mask bytes are row-major, top row first; diagonally touching pixels are separate.
    public static func boxes(
        mask: [UInt8], width: Int, height: Int, threshold: UInt8 = 128, minimumArea: Double = 0.01
    ) -> [ComicPanelCandidate] {
        guard width > 0, height > 0 else { return [] }
        let (count, overflow) = width.multipliedReportingOverflow(by: height)
        guard !overflow, mask.count >= count else { return [] }
        var pending = mask.prefix(count).map { $0 >= threshold }
        var stack: [Int] = []
        var result: [ComicPanelCandidate] = []
        for start in 0..<count where pending[start] {
            pending[start] = false
            stack.append(start)
            var minX = width, minY = height, maxX = -1, maxY = -1
            var filled = 0
            while let index = stack.popLast() {
                let x = index % width
                let y = index / width
                filled += 1
                minX = min(minX, x)
                maxX = max(maxX, x)
                minY = min(minY, y)
                maxY = max(maxY, y)
                if x > 0, pending[index - 1] { pending[index - 1] = false; stack.append(index - 1) }
                if x + 1 < width, pending[index + 1] { pending[index + 1] = false; stack.append(index + 1) }
                if y > 0, pending[index - width] { pending[index - width] = false; stack.append(index - width) }
                if y + 1 < height, pending[index + width] { pending[index + width] = false; stack.append(index + width) }
            }
            let boxWidth = maxX - minX + 1
            let boxHeight = maxY - minY + 1
            let rect = AIRect(
                x: Double(minX) / Double(width), y: Double(minY) / Double(height),
                width: Double(boxWidth) / Double(width), height: Double(boxHeight) / Double(height)
            )
            guard rect.area >= minimumArea else { continue }
            let fillRatio = Double(filled) / Double(boxWidth * boxHeight)
            result.append(ComicPanelCandidate(rect: rect, confidence: fillRatio))
        }
        return result
    }

}

import Foundation

/// Panel reading order: manga reads right to left, western comics left to right. Vertical
/// (webtoon) reading orders panels like left to right.
public enum ComicPanelReadingDirection: String, Codable, Sendable, CaseIterable {
    case leftToRight, rightToLeft
}

/// A detected panel before cleanup: a normalized, top-left-origin rectangle and the detector's
/// confidence (0…1).
public struct ComicPanelCandidate: Hashable, Sendable {
    public var rect: AIRect
    public var confidence: Double

    public init(rect: AIRect, confidence: Double = 1) {
        self.rect = rect
        self.confidence = confidence
    }
}

/// Turns raw detections into the panels of a page in reading order.
public enum ComicPanelLayout {
    public struct Options: Equatable, Sendable {
        /// Two detections overlapping at least this much (intersection over union) are one panel.
        public var duplicateIoU: Double
        /// A detection this much inside another one is a nested duplicate (a caption box, an
        /// inner frame line) and is dropped.
        public var containment: Double
        /// Smaller detections (share of the page) are noise.
        public var minimumArea: Double
        /// A detection covering this much of the page is the page border, not a panel.
        public var pageFrameArea: Double
        /// Neighbouring panels whose overlap across a gutter is below this share of the smaller
        /// one's extent still read as separate rows (or columns); skewed scans overlap slightly.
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

    /// Cleaned-up panels in reading order.
    public static func panels(
        from candidates: [ComicPanelCandidate], direction: ComicPanelReadingDirection, options: Options = .standard
    ) -> [AIRect] {
        ordered(deduplicated(candidates, options: options), direction: direction, gutterTolerance: options.gutterTolerance)
    }

    /// Clamps detections to the page and drops noise, the page border, grouping frames and
    /// duplicates. The result is in no particular order.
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
        // A frame around several panels (a tier, or the drawn page border inside the margins) is
        // a grouping when the detections inside it fill at least half of it.
        cleaned = cleaned.filter { container in
            let children = cleaned.filter { child in
                child.rect != container.rect && child.rect.area < container.rect.area
                    && child.rect.containmentRatio(in: container.rect) >= options.containment
            }
            guard children.count >= 2 else { return true }
            let filled = children.reduce(0) { $0 + $1.rect.intersectionArea(container.rect) }
            return filled < container.rect.area * 0.5
        }
        // Larger first, so a nested box (a caption) never suppresses the panel around it.
        let ranked = cleaned.sorted {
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

    /// Reading order by recursive gutter cuts: rows top to bottom first, then columns in the
    /// reading direction inside each row, and so on. A tall panel beside a stack of smaller ones
    /// therefore reads before or after the whole stack, as on the printed page. Panels that no
    /// gutter separates fall back to row banding.
    public static func ordered(
        _ rects: [AIRect], direction: ComicPanelReadingDirection, gutterTolerance: Double = Options.standard.gutterTolerance
    ) -> [AIRect] {
        guard rects.count > 1 else { return rects }
        let rows = groups(rects, tolerance: gutterTolerance, start: \.minY, end: \.maxY)
        if rows.count > 1 {
            return rows.flatMap { ordered($0, direction: direction, gutterTolerance: gutterTolerance) }
        }
        var columns = groups(rects, tolerance: gutterTolerance, start: \.minX, end: \.maxX)
        if columns.count > 1 {
            if direction == .rightToLeft { columns.reverse() }
            return columns.flatMap { ordered($0, direction: direction, gutterTolerance: gutterTolerance) }
        }
        return banded(rects, direction: direction)
    }

    /// Splits `rects` where the extents along one axis leave a gutter, in ascending order. A rect
    /// overlapping the group so far by less than `tolerance` of the smaller extent starts a new group.
    private static func groups(
        _ rects: [AIRect], tolerance: Double, start: KeyPath<AIRect, Double>, end: KeyPath<AIRect, Double>
    ) -> [[AIRect]] {
        let sorted = rects.sorted {
            if $0[keyPath: start] != $1[keyPath: start] { return $0[keyPath: start] < $1[keyPath: start] }
            return $0[keyPath: end] < $1[keyPath: end]
        }
        var result: [[AIRect]] = []
        var groupEnd = -Double.infinity
        var groupExtent = Double.infinity
        for rect in sorted {
            let extent = rect[keyPath: end] - rect[keyPath: start]
            let overlap = groupEnd - rect[keyPath: start]
            if result.isEmpty || overlap > tolerance * min(extent, groupExtent) {
                if result.isEmpty {
                    result.append([rect])
                } else {
                    result[result.count - 1].append(rect)
                }
                groupEnd = max(groupEnd, rect[keyPath: end])
                groupExtent = min(groupExtent, extent)
            } else {
                result.append([rect])
                groupEnd = rect[keyPath: end]
                groupExtent = extent
            }
        }
        return result
    }

    /// Fallback for panels no gutter separates: a panel overlapping the row's first panel by at
    /// least half of the smaller height joins that row; each row reads in the reading direction.
    private static func banded(_ rects: [AIRect], direction: ComicPanelReadingDirection) -> [AIRect] {
        let sorted = rects.sorted {
            if $0.minY != $1.minY { return $0.minY < $1.minY }
            return direction == .rightToLeft ? $0.midX > $1.midX : $0.midX < $1.midX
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
                if $0.midX != $1.midX { return direction == .rightToLeft ? $0.midX > $1.midX : $0.midX < $1.midX }
                return $0.minY < $1.minY
            }
        }
    }
}

/// Stepping through a page's panels with page turns at either end.
public enum ComicPanelStep: Equatable, Sendable {
    case panel(Int)
    /// No panel left in that direction: turn the page.
    case leavePage(forward: Bool)

    /// The next step from `current` (nil: the whole page is shown) through `count` panels.
    public static func step(from current: Int?, count: Int, forward: Bool) -> ComicPanelStep {
        guard count > 0 else { return .leavePage(forward: forward) }
        guard let current, (0..<count).contains(current) else {
            return forward ? .panel(0) : .leavePage(forward: false)
        }
        let next = current + (forward ? 1 : -1)
        return (0..<count).contains(next) ? .panel(next) : .leavePage(forward: forward)
    }

    /// The panel a page opens on after a turn: the first going forward, the last going back.
    public static func entryPanel(count: Int, forward: Bool) -> Int? {
        guard count > 0 else { return nil }
        return forward ? 0 : count - 1
    }
}

/// Bounding boxes of the foreground regions in a segmentation mask, for panel models that
/// output a per-pixel mask instead of boxes.
public enum ComicMaskPanelExtractor {
    /// `mask` is row-major, top row first; pixels at or above `threshold` are panel. Regions are
    /// 4-connected; boxes are normalized to the mask and those smaller than `minimumArea` dropped.
    public static func boxes(
        mask: [UInt8], width: Int, height: Int, threshold: UInt8 = 128, minimumArea: Double = 0.01
    ) -> [ComicPanelCandidate] {
        guard width > 0, height > 0, mask.count >= width * height else { return [] }
        var visited = [Bool](repeating: false, count: width * height)
        var stack: [Int] = []
        var result: [ComicPanelCandidate] = []
        for start in 0..<(width * height) where !visited[start] && mask[start] >= threshold {
            visited[start] = true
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
                for neighbour in neighbours(of: x, y, width: width, height: height)
                where !visited[neighbour] && mask[neighbour] >= threshold {
                    visited[neighbour] = true
                    stack.append(neighbour)
                }
            }
            let boxWidth = maxX - minX + 1
            let boxHeight = maxY - minY + 1
            let rect = AIRect(
                x: Double(minX) / Double(width), y: Double(minY) / Double(height),
                width: Double(boxWidth) / Double(width), height: Double(boxHeight) / Double(height)
            )
            guard rect.area >= minimumArea else { continue }
            // How solid the region is stands in for confidence: a filled panel scores 1.
            result.append(ComicPanelCandidate(rect: rect, confidence: Double(filled) / Double(boxWidth * boxHeight)))
        }
        return result
    }

    private static func neighbours(of x: Int, _ y: Int, width: Int, height: Int) -> [Int] {
        var list: [Int] = []
        list.reserveCapacity(4)
        if x > 0 { list.append(y * width + x - 1) }
        if x + 1 < width { list.append(y * width + x + 1) }
        if y > 0 { list.append((y - 1) * width + x) }
        if y + 1 < height { list.append((y + 1) * width + x) }
        return list
    }
}

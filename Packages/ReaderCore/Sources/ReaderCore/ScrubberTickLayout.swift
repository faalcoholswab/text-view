public struct ScrubberTick: Sendable, Equatable, Hashable {
    public let chapterIndex: Int
    public let position: Double
}

public enum ScrubberTickLayout {
    public static func coalesce(
        positions: [Double], minSpacing: Double = 0.018, maxTicks: Int = 48
    ) -> [ScrubberTick] {
        guard maxTicks > 0 else { return [] }
        let spacing = max(0, minSpacing)
        let sorted = positions.enumerated().compactMap { index, position -> ScrubberTick? in
            guard position.isFinite else { return nil }
            return ScrubberTick(chapterIndex: index, position: min(max(position, 0), 1))
        }.sorted {
            if $0.position == $1.position { return $0.chapterIndex < $1.chapterIndex }
            return $0.position < $1.position
        }
        guard let first = sorted.first, let last = sorted.last else { return [] }
        guard maxTicks > 1 else { return [first] }

        func spaced(by distance: Double) -> [ScrubberTick] {
            var result: [ScrubberTick] = []
            for tick in sorted {
                if let previous = result.last, tick.position - previous.position < distance {
                    continue
                }
                result.append(tick)
                if result.count > maxTicks { break }
            }
            return result
        }

        let ticks = spaced(by: spacing)
        guard ticks.count > maxTicks else { return ticks }
        let distributed = spaced(by: max(spacing, (last.position - first.position) / Double(maxTicks - 1)))
        return Array(distributed.prefix(maxTicks))
    }

    public static func activeChapterIndex(for progress: Double, chapterStarts: [Double]) -> Int? {
        guard !progress.isNaN else { return nil }
        let position = min(max(progress, 0), 1)
        var lower = 0
        var upper = chapterStarts.count
        while lower < upper {
            let middle = lower + (upper - lower) / 2
            if chapterStarts[middle] <= position {
                lower = middle + 1
            } else {
                upper = middle
            }
        }
        return lower > 0 ? lower - 1 : nil
    }

    public static func crossedChapterBoundary(
        from previous: Double, to current: Double, chapterStarts: [Double]
    ) -> Int? {
        let active = activeChapterIndex(for: current, chapterStarts: chapterStarts)
        return active == activeChapterIndex(for: previous, chapterStarts: chapterStarts) ? nil : active
    }
}

import Foundation

enum HistoryRange: String, CaseIterable {
    case month = "1 个月", quarter = "3 个月", year = "1 年", twoYears = "2 年", all = "全部"

    fileprivate var months: Int? {
        switch self {
        case .month: 1
        case .quarter: 3
        case .year: 12
        case .twoYears: 24
        case .all: nil
        }
    }
}

/// Dates are UTC calendar-day identifiers. Only the plotted path is sampled.
/// The readout and interval return use the original daily valuations.
struct HistoryWindow {
    let start: Date?
    let end: Date?
    let points: [ChartPoint]
    let sampled: [ChartPoint]
    let ticks: [Date]
    let opening: ChartPoint?
    let closing: ChartPoint?
    let estimatedPeriods: [ClosedRange<Date>]

    init(points history: [ChartPoint], range: HistoryRange, firstTrade: Date?, end: Date?, limit: Int = 240) {
        guard let first = firstTrade ?? history.first?.date, let last = end ?? history.last?.date, first <= last else {
            start = nil
            self.end = nil
            points = []
            sampled = []
            ticks = []
            opening = nil
            closing = nil
            estimatedPeriods = []
            return
        }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .gmt
        let cutoff = range.months.flatMap { calendar.date(byAdding: .month, value: -$0, to: last) }
        let lower = max(first, cutoff ?? first)
        start = lower
        self.end = last
        let slice = history.drop(while: { $0.date < lower }).prefix(while: { $0.date <= last })
        let visible = Array(slice)
        points = visible
        sampled = Self.sample(visible, limit: max(2, limit))
        let days = Int((last.timeIntervalSince(lower) / 86_400).rounded())
        let steps = min(5, days)
        ticks = (0...steps).map { i in
            let offset = (Double(days * i) / Double(max(1, steps))).rounded()
            return lower.addingTimeInterval(offset * 86_400)
        }

        // A weekend inside one continuous series is not a missing valuation.
        // Do not silently move a boundary across a known break.
        let prior = slice.startIndex > 0 ? history[slice.startIndex - 1] : nil
        opening = visible.first.flatMap { $0.date == lower || prior?.segment == $0.segment ? $0 : nil }
        closing = visible.last.flatMap { $0.date == last ? $0 : nil }

        var periods: [ClosedRange<Date>] = []
        for i in visible.indices where visible[i].estimated {
            let point = visible[i]
            if i > 0, visible[i - 1].estimated, visible[i - 1].segment == point.segment {
                let begin = periods.removeLast().lowerBound
                periods.append(begin...point.date)
            } else {
                periods.append(point.date...point.date)
            }
        }
        estimatedPeriods = periods
    }

    var intervalReturn: Double? {
        guard let opening, let closing, opening.date < closing.date,
              opening.segment == closing.segment, opening.returnPct > -100 else { return nil }
        let change = (100 + closing.returnPct) / (100 + opening.returnPct) - 1
        return change.isFinite ? change : nil
    }

    func nearest(to date: Date?) -> ChartPoint? {
        guard let date, !points.isEmpty else { return nil }
        let i = Self.lowerBound(date, in: points)
        if i > 0, i < points.count, points[i - 1].segment == points[i].segment {
            return points[Self.closest(date, insertion: i, in: points)]
        }
        // Keep the boundary points selectable, without snapping deep into a gap.
        let point = points[Self.closest(date, insertion: i, in: points)]
        return abs(point.date.timeIntervalSince(date)) <= 43_200 ? point : nil
    }

    private static func lowerBound(_ date: Date, in points: [ChartPoint]) -> Int {
        var lo = 0, hi = points.count
        while lo < hi {
            let mid = lo + (hi - lo) / 2
            if points[mid].date < date { lo = mid + 1 } else { hi = mid }
        }
        return lo
    }

    private static func closest(_ date: Date, insertion i: Int, in points: [ChartPoint]) -> Int {
        guard i > 0 else { return 0 }
        guard i < points.count else { return i - 1 }
        return date.timeIntervalSince(points[i - 1].date) <= points[i].date.timeIntervalSince(date) ? i - 1 : i
    }

    private static func sample(_ points: [ChartPoint], limit: Int) -> [ChartPoint] {
        guard points.count > limit else { return points }
        var required: Set<Int> = [0, points.count - 1]
        var transitions = Set<Int>()
        for i in 1..<points.count {
            if points[i - 1].segment != points[i].segment {
                required.insert(i - 1)
                required.insert(i)
            } else if points[i - 1].estimated != points[i].estimated {
                transitions.insert(i - 1)
                transitions.insert(i)
            }
        }
        // Keep both ends of every disconnected run, including isolated days.
        // Frequent estimate changes must not grow the plotting budget.
        if required.count > limit {
            // More breakpoints than pixels: sample the whole span and retain
            // each point's segment so no line is drawn across missing days.
            required = [0, points.count - 1]
        } else if required.union(transitions).count <= limit {
            required.formUnion(transitions)
        }
        let anchors = required.sorted()
        var divisions = Array(repeating: 1, count: anchors.count - 1)
        let spans = divisions.indices.map { points[anchors[$0 + 1]].date.timeIntervalSince(points[anchors[$0]].date) }
        // Assign extra intervals to the longest time step, never to a gap or
        // to a span that has already exhausted its actual observations.
        var remaining = limit - anchors.count
        while remaining > 0 {
            var best: Int?
            var longest = 0.0
            for i in divisions.indices where divisions[i] < anchors[i + 1] - anchors[i] {
                let step = spans[i] / Double(divisions[i])
                if step > longest { best = i; longest = step }
            }
            guard let best else { break }
            divisions[best] += 1
            remaining -= 1
        }

        var result = [points[0]]
        for i in divisions.indices {
            let left = anchors[i], right = anchors[i + 1], count = divisions[i]
            let step = spans[i] / Double(count)
            var previous = left
            for j in 1..<count {
                let target = points[left].date.addingTimeInterval(Double(j) * step)
                let nearest = closest(target, insertion: lowerBound(target, in: points), in: points)
                // Keep days unique and reserve enough observations for the remaining targets.
                previous = min(max(previous + 1, nearest), right - (count - j))
                result.append(points[previous])
            }
            result.append(points[right])
        }
        return result
    }
}

import XCTest
@testable import FinanceCore

final class HistoryWindowTests: XCTestCase {
    private let base = LedgerDates.parse("2025-01-01")!

    private func day(_ i: Int) -> Date { base.addingTimeInterval(Double(i) * 86_400) }

    private func point(_ i: Int, segment: Int = 0, estimated: Bool = false) -> ChartPoint {
        var result = ChartPoint(date: day(i), valueCNY: Decimal(100 + i), returnPct: Double(i))
        result.segment = segment
        result.estimated = estimated
        return result
    }

    func testCalendarRangesIncludeLeapDayAndClampToFirstTrade() throws {
        let first = try XCTUnwrap(LedgerDates.parse("2020-06-04"))
        let last = try XCTUnwrap(LedgerDates.parse("2024-02-29"))
        let expected = ["2024-01-29", "2023-11-29", "2023-02-28", "2022-02-28", "2020-06-04"]
        XCTAssertEqual(HistoryRange.allCases.count, expected.count)
        for (range, date) in zip(HistoryRange.allCases, expected) {
            let window = HistoryWindow(points: [], range: range, firstTrade: first, end: last)
            XCTAssertEqual(window.start, LedgerDates.parse(date))
            XCTAssertEqual(window.end, last)
            XCTAssertEqual(window.ticks.first, window.start)
            XCTAssertEqual(window.ticks.last, window.end)
            XCTAssertLessThanOrEqual(window.ticks.count, 6)
            XCTAssertTrue(window.sampled.isEmpty)
            XCTAssertNil(window.intervalReturn)
        }
        let recent = HistoryWindow(points: [point(4), point(7)], range: .twoYears, firstTrade: day(4), end: nil)
        XCTAssertEqual(recent.start, day(4))
        XCTAssertEqual(recent.ticks, (4...7).map(day))
        XCTAssertEqual(recent.sampled.map(\.date), [day(4), day(7)])
    }

    func testFourYearsFitTheSameBudgetWithoutCroppingOrChangingDailyReadout() throws {
        let history = (0...1434).map { point($0) }
        let all = HistoryWindow(points: history, range: .all, firstTrade: nil, end: nil)
        XCTAssertEqual(all.points.count, 1435)
        XCTAssertEqual(all.sampled.map(\.date), (0...239).map { day($0 * 6) })
        XCTAssertEqual(all.nearest(to: day(37))?.valueCNY, 137)
        XCTAssertEqual(try XCTUnwrap(all.intervalReturn), 14.34, accuracy: 1e-10)
        let year = HistoryWindow(points: history, range: .year, firstTrade: day(0), end: nil)
        XCTAssertEqual(year.sampled.count, all.sampled.count)
        XCTAssertEqual(year.sampled.first?.date, year.start)
        XCTAssertEqual(year.sampled.last?.date, all.sampled.last?.date)
        XCTAssertEqual(Set(year.sampled.map(\.date)).count, 240)
        XCTAssertGreaterThan(year.points.count, year.sampled.count)
    }

    func testElapsedTimeNotNumberOfRowsDeterminesTheStep() {
        let offsets = Array(0...51) + [100, 150, 200, 250]
        let window = HistoryWindow(points: offsets.map { point($0) }, range: .all,
                                   firstTrade: day(0), end: day(250), limit: 6)
        XCTAssertEqual(window.sampled.map(\.date), [0, 50, 100, 150, 200, 250].map(day))
        XCTAssertEqual(window.nearest(to: day(180))?.date, day(200))
    }

    func testGapsKeepBothSidesAndIsolatedDaysWithoutAnIntervalReturn() {
        let history = (0...8).map { point($0) } + [point(35, segment: 1)] +
            (50...62).map { point($0, segment: 2) }
        let window = HistoryWindow(points: history, range: .all, firstTrade: day(0), end: day(62), limit: 5)
        XCTAssertEqual(window.sampled.map(\.date), [0, 8, 35, 50, 62].map(day))
        XCTAssertNil(window.intervalReturn)
        XCTAssertNil(window.nearest(to: day(19)))
        XCTAssertEqual(window.nearest(to: day(35))?.date, day(35))
        let cropped = HistoryWindow(points: history, range: .month, firstTrade: day(0), end: day(62))
        XCTAssertNil(cropped.opening)
        XCTAssertEqual(cropped.closing?.date, day(62))
        XCTAssertNil(cropped.intervalReturn)
    }

    func testIncompleteEdgesAndMarketWeekendAreNotConfused() throws {
        // February 5 less a month is Sunday January 5, between Friday and Monday.
        let history = [point(2), point(5), point(35)]
        let month = HistoryWindow(points: history, range: .month, firstTrade: day(2), end: day(35))
        XCTAssertEqual(month.start, day(4))
        XCTAssertEqual(month.opening?.date, day(5))
        XCTAssertEqual(try XCTUnwrap(month.intervalReturn), 135.0 / 105 - 1, accuracy: 1e-10)
        let all = HistoryWindow(points: history, range: .all, firstTrade: day(0), end: day(45))
        XCTAssertNil(all.opening)
        XCTAssertNil(all.closing)
        XCTAssertNil(all.intervalReturn)
        XCTAssertNil(all.nearest(to: day(43)))
        XCTAssertNil(all.nearest(to: nil))
    }

    func testEstimatedRunsUseFullResolutionAndRetainTransitions() {
        let history = (0...100).map { point($0, estimated: (27...39).contains($0) || $0 == 91) }
        let window = HistoryWindow(points: history, range: .all, firstTrade: nil, end: nil, limit: 12)
        XCTAssertEqual(window.estimatedPeriods, [day(27)...day(39), day(91)...day(91)])
        let dates = Set(window.sampled.map(\.date))
        XCTAssertEqual(dates.count, 12)
        XCTAssertTrue(Set([0, 26, 27, 39, 40, 90, 91, 92, 100].map(day)).isSubset(of: dates))
        let alternating = (0...100).map { point($0, estimated: $0.isMultiple(of: 2)) }
        let busy = HistoryWindow(points: alternating, range: .all, firstTrade: nil, end: nil, limit: 12)
        XCTAssertEqual(busy.sampled.count, 12)
        XCTAssertEqual(busy.estimatedPeriods.count, 51)
    }

    func testMoreIsolatedDaysThanLimitStillFitAndNeverBridgeGaps() {
        let points = (0...500).map { point($0 * 3, segment: $0) }
        let result = HistoryWindow(points: points, range: .all, firstTrade: nil, end: nil)
        XCTAssertEqual(result.sampled.count, 240)
        XCTAssertEqual(Set(result.sampled.map(\.segment)).count, 240)
        XCTAssertEqual(result.sampled.first?.date, day(0))
        XCTAssertEqual(result.sampled.last?.date, day(1500))
        XCTAssertNil(result.intervalReturn)
    }

    func testLegacySnapshotAndHistorySettingPreserveDefaults() throws {
        let encoder = JSONEncoder(), decoder = JSONDecoder()
        let json = Data(#"{"date":0,"valueCNY":100,"returnPct":0}"#.utf8)
        let point = try decoder.decode(ChartPoint.self, from: json)
        XCTAssertFalse(point.estimated)
        XCTAssertEqual(point.segment, 0)
        var settings = try decoder.decode(HistoryPreferences.self, from: Data(#"{"automatic":false}"#.utf8))
        XCTAssertTrue(settings.estimatesEnabled)
        XCTAssertFalse(settings.automatic)
        settings.estimateMissingPrices = false
        settings.automatic = true
        let reopened = try decoder.decode(HistoryPreferences.self, from: encoder.encode(settings))
        XCTAssertFalse(reopened.estimatesEnabled)
        XCTAssertTrue(reopened.automatic)
    }

    func testEmptyAndSingleDateAreSafe() {
        let empty = HistoryWindow(points: [], range: .all, firstTrade: nil, end: nil)
        XCTAssertNil(empty.start)
        XCTAssertNil(empty.end)
        XCTAssertTrue(empty.ticks.isEmpty)
        XCTAssertNil(empty.nearest(to: day(0)))
        let one = HistoryWindow(points: [point(0)], range: .month, firstTrade: nil, end: nil, limit: 0)
        XCTAssertEqual(one.ticks, [day(0)])
        XCTAssertEqual(one.sampled.count, 1)
        XCTAssertNil(one.intervalReturn)
    }
}

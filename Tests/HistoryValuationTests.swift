import Foundation
import XCTest
@testable import FinanceCore

final class HistoryValuationTests: XCTestCase {
    private let start = LedgerDates.parse("2026-11-02")!

    private func day(_ index: Int) -> Date {
        start.addingTimeInterval(Double(index) * 86_400)
    }

    private func trade(_ index: Int, _ kind: String, _ quantity: Decimal, _ price: Decimal,
                       asset: String = "m", account: String = "a") -> LedgerData.Trade {
        .init(id: "\(account)-\(asset)-\(index)", accountId: account, assetId: asset, tradeType: kind,
              tradeTime: day(index).addingTimeInterval(3_600), price: price, quantity: quantity)
    }

    private func manual(_ index: Int, _ price: Decimal, asset: String = "m") -> LedgerData.Manual {
        .init(id: "\(asset)-\(index)", assetId: asset, price: price, recordedAt: day(index).addingTimeInterval(7_200))
    }

    private func snapshot(_ trades: [LedgerData.Trade], prices: [LedgerData.Manual] = [],
                          rates: [LedgerData.Rate] = [], through last: Int = 5) -> PortfolioSnapshot {
        let data = LedgerData(
            accounts: [.init(id: "a", name: "甲"), .init(id: "b", name: "乙")],
            assets: [
                .init(id: "m", symbol: "M", name: "手工甲", assetType: "Custom", currency: "CNY"),
                .init(id: "n", symbol: "N", name: "手工乙", assetType: "Custom", currency: "CNY"),
                .init(id: "f", symbol: "F", name: "外币", assetType: "Custom", currency: "USD")
            ],
            trades: trades, manual: prices, quotes: [], rates: rates)
        return data.snapshot(at: day(last).addingTimeInterval(10_800))
    }

    func testCostEstimateStartsAtTradeAndYieldsToManualBackfill() throws {
        let trades = [trade(0, "BUY", 4, 10), trade(1, "BUY", 1, 20)]
        let original = snapshot(trades, prices: [manual(3, 15), manual(5, 18)])
        XCTAssertEqual(original.historyStart, day(0))
        XCTAssertEqual(original.historyEnd, day(5))
        XCTAssertEqual(original.performance.map(\.date), [day(3), day(5)])
        XCTAssertEqual(original.performance.map(\.valueCNY), [75, 90])
        XCTAssertFalse(original.performance.contains(where: \.estimated))
        let preview = try XCTUnwrap(original.estimatedPerformance)
        XCTAssertEqual(preview.map(\.date), [0, 1, 2, 3, 5].map(day))
        XCTAssertEqual(preview.map(\.valueCNY), [40, 60, 60, 75, 90])
        XCTAssertEqual(preview.map(\.estimated), [true, true, true, false, false])
        XCTAssertEqual(original.holdings.first?.price, 18)
        XCTAssertEqual(try XCTUnwrap(original.performance.last).returnPct, 20, accuracy: 1e-8)
        XCTAssertEqual(try XCTUnwrap(preview.last).returnPct, 50, accuracy: 1e-8)

        // The earlier manual value is carried forward to the second buy. No
        // future observation or estimated value is used to fill earlier dates.
        let corrected = snapshot(trades, prices: [manual(0, 11), manual(3, 15), manual(5, 18)])
        XCTAssertEqual(corrected.performance.map(\.valueCNY), [44, 55, 75, 90])
        XCTAssertNil(corrected.estimatedPerformance)
        XCTAssertFalse(corrected.warningDetails?.contains { $0.kind == .valuationGap } == true)
    }

    func testEstimatesUseAccountCostAfterDistributionAndPartialSaleWithoutSettingSpotPrice() throws {
        let result = snapshot([
            trade(0, "BUY", 4, 10), trade(1, "BUY", 2, 40, account: "b"),
            trade(2, "SHARE_DIVIDEND", 4, 0), trade(3, "SELL", 4, 25),
            trade(4, "SELL", 1, 65, account: "b")
        ], through: 4)
        // A's 8 post-distribution shares cost 40, so selling four releases 20.
        // B's shares retain their independent cost of 40 per unit.
        let preview = try XCTUnwrap(result.estimatedPerformance)
        XCTAssertEqual(preview.map(\.valueCNY), [40, 120, 120, 100, 60])
        XCTAssertTrue(preview.allSatisfy(\.estimated))
        XCTAssertTrue(result.performance.isEmpty)
        XCTAssertTrue(result.warningDetails?.contains { $0.kind == .valuationGap } == true)
        XCTAssertEqual(result.holdings.count, 2)
        XCTAssertTrue(result.holdings.allSatisfy { $0.price == nil && $0.valueCNY == nil && $0.quoteDate == nil })
        XCTAssertNil(result.overview.valueCNY)
    }

    func testGapsPreserveEarlySegmentAndResetReturnOnlyOnResumption() throws {
        let result = snapshot([trade(0, "BUY", 1, 10), trade(2, "BUY", 1, 20, asset: "n")],
                              prices: [manual(0, 10), manual(1, 12), manual(3, 14),
                                       manual(4, 6, asset: "n"), manual(5, 8, asset: "n")])
        let actual = result.performance
        XCTAssertEqual(actual.map(\.date), [day(0), day(1), day(4), day(5)])
        XCTAssertEqual(actual.map(\.valueCNY), [10, 12, 20, 22])
        XCTAssertEqual(actual.map(\.segment), [0, 0, 1, 1])
        XCTAssertEqual(try XCTUnwrap(actual.first { $0.date == day(1) }).returnPct, 20, accuracy: 1e-8)
        XCTAssertEqual(try XCTUnwrap(actual.first { $0.date == day(4) }).returnPct, 0, accuracy: 1e-8)
        XCTAssertEqual(try XCTUnwrap(actual.last).returnPct, 10, accuracy: 1e-8)
        let window = HistoryWindow(points: actual, range: .all, firstTrade: result.historyStart, end: result.historyEnd)
        XCTAssertNil(window.intervalReturn)
        let estimate = try XCTUnwrap(result.estimatedPerformance)
        XCTAssertEqual(estimate.map(\.valueCNY), [10, 12, 32, 34, 20, 22])
        XCTAssertEqual(estimate.map(\.estimated), [false, false, true, true, false, false])
    }

    func testUnvaluedTailKeepsPastPricesAndNeverTreatsGiftAsZeroValue() throws {
        let result = snapshot([trade(0, "BUY", 1, 10), trade(2, "GIFT", 4, 0, asset: "n")],
                              prices: [manual(0, 10), manual(1, 12), manual(3, 14)], through: 3)
        XCTAssertEqual(result.historyEnd, day(3))
        XCTAssertEqual(result.performance.map(\.valueCNY), [10, 12])
        XCTAssertNil(result.estimatedPerformance)
        let window = HistoryWindow(points: result.performance, range: .all,
                                   firstTrade: result.historyStart, end: result.historyEnd)
        XCTAssertNil(window.intervalReturn)
        let zero = snapshot([trade(0, "GIFT", 4, 0)], prices: [manual(0, 0)], through: 0)
        XCTAssertEqual(zero.performance.map(\.valueCNY), [0])
        XCTAssertNil(zero.estimatedPerformance)
    }

    func testLongUnquotedPeriodAndFlatPeriodHoldUntilNextTransaction() throws {
        let result = snapshot([trade(0, "BUY", 2, 10), trade(50, "SELL", 2, 12),
                               trade(500, "BUY", 1, 14)], prices: [manual(500, 14)], through: 501)
        let history = try XCTUnwrap(result.estimatedPerformance)
        XCTAssertEqual(history.map(\.date), [0, 49, 50, 499, 500].map(day))
        XCTAssertEqual(history.map(\.valueCNY), [20, 20, 0, 0, 14])
        XCTAssertEqual(history.map(\.estimated), [true, true, false, false, false])
        XCTAssertEqual(try XCTUnwrap(history.last).returnPct, 20, accuracy: 1e-8)
        XCTAssertEqual(result.performance.map(\.date), [50, 499, 500].map(day))
        let encoded = try JSONEncoder().encode(result)
        let copy = try JSONDecoder().decode(PortfolioSnapshot.self, from: encoded)
        XCTAssertEqual(copy.estimatedPerformance?.map(\.estimated), history.map(\.estimated))
        XCTAssertEqual(copy.historyStart, day(0))
        XCTAssertEqual(copy.historyEnd, day(500))
    }

    func testMissingRateCannotBeReplacedByCostAndSuppliedRateConvertsOnlyOnce() throws {
        let trades = [trade(0, "BUY", 2, 10, asset: "f"), trade(1, "BUY", 1, 4, asset: "f")]
        let missing = snapshot(trades, through: 1)
        XCTAssertTrue(missing.performance.isEmpty)
        XCTAssertNil(missing.estimatedPerformance)
        let rate = LedgerData.Rate(pair: "USD/CNY", targetCurrency: "USD", baseCurrency: "CNY",
                                   rate: 7, status: "ok", asOf: "2026-11-02")
        let converted = snapshot(trades, rates: [rate], through: 1)
        XCTAssertEqual(try XCTUnwrap(converted.estimatedPerformance).map(\.valueCNY), [140, 168])
        XCTAssertTrue(converted.performance.isEmpty)
        XCTAssertNil(converted.holdings.first?.price)
    }
}

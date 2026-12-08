import XCTest
@testable import FinanceCore

final class HoldingQuoteTimeTests: XCTestCase {
    private let shanghai = TimeZone(identifier: "Asia/Shanghai")!
    private let newYork = TimeZone(identifier: "America/New_York")!

    private func holding(_ raw: String?, type: String = "Stock", price: Decimal? = 10) throws -> Holding {
        let now = try XCTUnwrap(LedgerDates.parse("2026-12-08T09:40:00Z"))
        let data = LedgerData(
            accounts: [.init(id: "a", name: "测试")],
            assets: [.init(id: "x", symbol: "X", name: "X", assetType: type, currency: "USD")],
            trades: [.init(id: "buy", accountId: "a", assetId: "x", tradeType: "BUY",
                           tradeTime: now.addingTimeInterval(-86400 * 30), price: 1, quantity: 1)],
            manual: [], quotes: [.init(assetId: "x", source: "test", currentPrice: price,
                                       quoteStatus: "ok", quoteAsOf: raw, quoteFetchedAt: now,
                                       history: [:], historyStatus: "pending")], rates: [])
        return try XCTUnwrap(data.snapshot(at: now).holdings.first)
    }

    func testShowsPriceTimeEvenForStaleQuotesWithoutFX() throws {
        let value = try holding("2026-12-01T21:03:47.123Z")
        XCTAssertNil(value.fxToCNY)
        XCTAssertTrue(value.stale)
        let text = HoldingQuoteTime(value, timeZone: shanghai)
        XCTAssertEqual(text.day, "2026-12-02")
        XCTAssertEqual(text.clock, "05:03")
        XCTAssertEqual(text.detail, "2026-12-02 05:03:47 · Asia/Shanghai")
        XCTAssertEqual(HoldingQuoteTime(value, timeZone: newYork).clock, "16:03")
    }

    func testDayOnlySurvivesSnapshotTransferWithoutTimezoneShift() throws {
        let value = try holding("2026-12-07")
        let copy = try JSONDecoder().decode(Holding.self, from: JSONEncoder().encode(value))
        let text = HoldingQuoteTime(copy, timeZone: newYork)
        XCTAssertEqual(text.detail, "2026-12-07")
        XCTAssertNil(text.clock)
        let midnight = try holding("2026-12-07T00:00:00Z")
        XCTAssertEqual(HoldingQuoteTime(midnight, timeZone: newYork).detail, "2026-12-06 19:00:00 · America/New_York")
    }

    func testFundNAVHidesSyntheticCloseTime() throws {
        let value = try holding("2026-12-07T07:00:00Z", type: "FundCN")
        let text = HoldingQuoteTime(value, timeZone: TimeZone(identifier: "America/Los_Angeles")!)
        XCTAssertEqual(text.detail, "2026-12-07")
        XCTAssertNil(text.clock)
    }

    func testMissingQuoteNeverUsesTheFetchTime() throws {
        XCTAssertEqual(HoldingQuoteTime(try holding(nil)).detail, "时间未知")
        XCTAssertEqual(HoldingQuoteTime(try holding("unknown")).detail, "时间未知")
        XCTAssertEqual(HoldingQuoteTime(try holding("2026-12-07", price: nil)).detail, "缺价")
    }
}

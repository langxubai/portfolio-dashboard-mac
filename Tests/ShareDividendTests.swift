import XCTest
@testable import FinanceCore

final class ShareDividendTests: XCTestCase {
    private let start = LedgerDates.parse("2026-11-02T04:00:00Z")!
    private func day(_ offset: Int) -> Date { start.addingTimeInterval(Double(offset * 86400)) }
    private var now: Date { day(4) }

    private func ledger() -> LedgerData {
        let quote = LedgerData.Quote(assetId: "x", source: "test", currentPrice: 10, quoteStatus: "ok",
                                     quoteAsOf: "2026-11-06", quoteFetchedAt: now,
                                     history: ["2026-11-02": 10, "2026-11-03": 10], historyStatus: "ok")
        return LedgerData(accounts: [.init(id: "a", name: "甲"), .init(id: "b", name: "乙")],
                          assets: [.init(id: "x", symbol: "X", name: "测试", assetType: "Stock", currency: "CNY")],
                          trades: [], manual: [], quotes: [quote], rates: [])
    }

    private func order(_ offset: Int, _ side: String, _ units: Decimal, price: Decimal = 10,
                       account: String = "a") -> LedgerChange {
        .record(.init(id: "\(account)-\(offset)", accountID: account, assetID: "x", tradeType: side,
                      tradeTime: day(offset), quantity: units, price: price))
    }

    func testBackfillRepairsOnlyTheAffectedAccountAndKeepsOriginalSale() throws {
        var data = ledger()
        try data.apply(order(0, "BUY", 8), at: now)
        try data.apply(order(0, "BUY", 5, account: "b"), at: now)
        data.trades.append(.init(id: "imported", accountId: "a", assetId: "x", tradeType: "SELL",
                                 tradeTime: day(3), price: 10, quantity: 10))
        XCTAssertTrue(data.snapshot(at: now).warnings.contains { $0.contains("超出持仓") })
        let issue = try XCTUnwrap(data.snapshot(at: now).warningDetails?.first { $0.kind == .oversold })
        XCTAssertTrue(issue.detail.contains(LedgerWarning.tradeTime(day(3))))
        XCTAssertEqual(issue.accountID, "a")
        XCTAssertEqual(issue.assetID, "x")
        try data.apply(order(1, "SHARE_DIVIDEND", 2, price: 0), at: now)
        let fixed = data.snapshot(at: now)
        XCTAssertFalse(fixed.warnings.contains { $0.contains("超出持仓") })
        XCTAssertEqual(fixed.holdings.map(\.accountID), ["b"])
        XCTAssertEqual(fixed.holdings.first?.quantity, 5)
        XCTAssertEqual(fixed.records.first { $0.id == "imported" }?.quantity, 10)
        XCTAssertNoThrow(try fixed.deletion(accountID: "a"))
        XCTAssertThrowsError(try fixed.deletion(accountID: "b"))
    }

    func testBothDistributionsIncreaseReturnWithoutExternalDeposits() throws {
        for (side, price, expectedCost) in [("SHARE_DIVIDEND", 0, 8), ("REINVEST", 10, 10)] {
            var data = ledger()
            try data.apply(order(0, "BUY", 8), at: now)
            try data.apply(order(1, side, 2, price: Decimal(price)), at: now)
            let snapshot = data.snapshot(at: now)
            let holding = try XCTUnwrap(snapshot.holdings.first)
            XCTAssertEqual(holding.quantity, 10)
            XCTAssertEqual(holding.averageCost, Decimal(expectedCost))
            XCTAssertEqual(snapshot.availableToSell(accountID: "a", assetID: "x", at: now), 10)
            XCTAssertEqual(try XCTUnwrap(snapshot.performance.last).returnPct, 25, accuracy: 0.000001)
            XCTAssertThrowsError(try data.apply(order(2, "SELL", Decimal(string: "10.000001")!), at: now))
            try data.apply(order(2, "SELL", 10), at: now)
            let sold = data.snapshot(at: now)
            XCTAssertTrue(sold.holdings.isEmpty)
            XCTAssertEqual(try XCTUnwrap(sold.performance.last).returnPct, 25, accuracy: 0.000001)
        }
    }

    func testLaterCreditsReleaseOnlyTheirOwnSharesAndBelongToTheClosedCycle() throws {
        var data = ledger()
        try data.apply(order(0, "BUY", 8), at: now)
        try data.apply(order(1, "DIVIDEND", 8, price: 1), at: now)
        try data.apply(order(2, "SHARE_DIVIDEND", 2, price: 0), at: now)
        try data.apply(order(3, "REINVEST", 1), at: now)
        try data.apply(order(4, "SELL", 10), at: now)
        let partial = data.snapshot(at: now)
        XCTAssertEqual(partial.holdings.first?.quantity, 1)
        XCTAssertEqual(partial.availableToSell(accountID: "a", assetID: "x", at: day(1)), 1)
        XCTAssertThrowsError(try partial.deletion(accountID: "a"))
        try data.apply(.record(.init(id: "extra", accountID: "a", assetID: "x", tradeType: "SELL",
                                     tradeTime: day(1).addingTimeInterval(1), quantity: 1, price: 10)), at: now)
        let closed = data.snapshot(at: now)
        XCTAssertTrue(closed.holdings.isEmpty)
        XCTAssertNoThrow(try closed.deletion(recordIDs: ["a-2"]))
        XCTAssertNoThrow(try closed.deletion(recordIDs: ["a-3"]))
        for id in ["a-2", "a-3", "a-4"] {
            let row = try XCTUnwrap(closed.records.first { $0.id == id })
            let group = try XCTUnwrap(closed.closedTrades(containing: row))
            XCTAssertEqual(Set(group.records.map(\.id)), ["a-0", "extra", "a-2", "a-3", "a-4"])
        }
    }

    func testDistributionPrecisionAndLedgerRestrictions() throws {
        var data = ledger()
        try data.apply(order(0, "BUY", 8), at: now)
        let before = data.snapshot(at: now)
        for side in ["SHARE_DIVIDEND", "REINVEST", "GIFT"] {
            let price: Decimal = side == "REINVEST" ? 2 : 0
            let valid = order(1, side, 1, price: price)
            XCTAssertNoThrow(try valid.validate(in: before, now: now, precision: .local))
            XCTAssertThrowsError(try valid.validate(in: before, now: now, precision: .shared))
            for units in [Decimal.zero, -1, Decimal(string: "0.123456789")!] {
                XCTAssertThrowsError(try order(1, side, units, price: price).validate(in: before, now: now))
            }
            XCTAssertNoThrow(try order(1, side, Decimal(string: "0.12345678")!, price: price).validate(in: before, now: now))
        }
        XCTAssertThrowsError(try data.apply(order(1, "SHARE_DIVIDEND", 1, price: 1), at: now))
        XCTAssertThrowsError(try data.apply(order(1, "GIFT", 1, price: 1), at: now))
        let freeBuy = order(1, "BUY", 1, price: 0)
        XCTAssertThrowsError(try freeBuy.validate(in: before, now: now, precision: .shared))
        XCTAssertNoThrow(try order(1, "BUY", 1, price: 2).validate(in: before, now: now, precision: .shared))
        for side in ["SELL", "DIVIDEND", "REINVEST"] {
            XCTAssertThrowsError(try data.apply(order(1, side, 1, price: 0), at: now))
        }
        try data.apply(freeBuy, at: now)
        XCTAssertEqual(data.snapshot(at: now).records.first?.tradeType, "BUY")
    }
}

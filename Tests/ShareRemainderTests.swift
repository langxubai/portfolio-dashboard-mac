import XCTest
@testable import FinanceCore

final class ShareRemainderTests: XCTestCase {
    private let start = LedgerDates.parse("2026-11-02")!.addingTimeInterval(12 * 3600)
    private var now: Date { start.addingTimeInterval(2 * 86400) }

    private func ledger(_ type: String = "Stock") -> LedgerData {
        let quote = LedgerData.Quote(assetId: "x", source: "test", currentPrice: 10, quoteStatus: "ok",
                                     quoteAsOf: "2026-11-04", quoteFetchedAt: now,
                                     history: ["2026-11-02": 10, "2026-11-03": 10], historyStatus: "ok")
        return LedgerData(accounts: [.init(id: "a", name: "A"), .init(id: "b", name: "B")],
                          assets: [.init(id: "x", symbol: "X", name: "X", assetType: type, currency: "CNY")],
                          trades: [], manual: [], quotes: [quote], rates: [])
    }

    private func order(_ day: Int, _ side: String, _ units: String,
                       account: String = "a", price: Decimal = 10) -> LedgerChange {
        .record(.init(id: "\(account)-\(day)", accountID: account, assetID: "x", tradeType: side,
                      tradeTime: start.addingTimeInterval(Double(day) * 86400),
                      quantity: Decimal(string: units)!, price: price))
    }

    func testBothSignsCloseWithoutChangingTransactionsOrSaleProceeds() throws {
        for (sold, expectedPercent) in [("0.99999901", -0.000099), ("1.00000099", 0.000099)] {
            var data = ledger()
            try data.apply(order(0, "BUY", "1"), at: now)
            try data.apply(order(1, "SELL", sold), at: now)
            let snapshot = data.snapshot(at: now)
            XCTAssertTrue(snapshot.holdings.isEmpty)
            XCTAssertEqual(snapshot.availableToSell(accountID: "a", assetID: "x", at: now), 0)
            let sale = try XCTUnwrap(snapshot.records.first)
            XCTAssertEqual(sale.quantity, Decimal(string: sold))
            XCTAssertFalse(snapshot.warnings.contains { $0.contains("超出持仓") })
            let closing = try XCTUnwrap(snapshot.performance.last)
            XCTAssertEqual(closing.valueCNY, 0)
            XCTAssertEqual(closing.returnPct, expectedPercent, accuracy: 0.000001)
            XCTAssertEqual(snapshot.closedTrades(containing: sale)?.records.count, 2)
            XCTAssertTrue(try snapshot.deletion(accountID: "a").usedShareTolerance)
            XCTAssertFalse(try snapshot.deletion(recordIDs: [sale.id]).usedShareTolerance)
            XCTAssertNoThrow(try snapshot.deletion(recordIDs: ["a-0"]))
            XCTAssertThrowsError(try data.apply(order(2, "SELL", "0.00000001"), at: now))
        }
    }

    func testExactThresholdRemainsHeldOrRejectsOversale() throws {
        var data = ledger()
        try data.apply(order(0, "BUY", "1"), at: now)
        XCTAssertThrowsError(try data.apply(order(1, "SELL", "1.000001"), at: now))
        try data.apply(order(1, "SELL", "0.999999"), at: now)
        let snapshot = data.snapshot(at: now)
        XCTAssertEqual(snapshot.holdings.first?.quantity, Decimal(string: "0.000001"))
        XCTAssertEqual(snapshot.availableToSell(accountID: "a", assetID: "x", at: now), Decimal(string: "0.000001"))
        XCTAssertThrowsError(try snapshot.deletion(accountID: "a"))
    }

    func testNewCostAndOtherAccountSurviveClosure() throws {
        for type in ["Stock", "ETF", "Fund", "FundCN", "Custom"] {
            var data = ledger(type)
            try data.apply(order(0, "BUY", "1"), at: now)
            try data.apply(order(0, "BUY", "3", account: "b"), at: now)
            try data.apply(order(1, "SELL", "0.9999994"), at: now)
            let closed = data.snapshot(at: now)
            XCTAssertEqual(closed.holdings.map(\.accountID), ["b"], type)
            XCTAssertNoThrow(try closed.deletion(accountID: "a"))
            XCTAssertThrowsError(try closed.deletion(accountID: "b"))
            try data.apply(order(2, "BUY", "2", price: 47), at: now)
            let reopened = try XCTUnwrap(data.snapshot(at: now).holdings.first { $0.accountID == "a" })
            XCTAssertEqual(reopened.quantity, 2, type)
            XCTAssertEqual(reopened.averageCost, 47, type)
        }
    }

    func testSmallInitialPositionAndStrictInstrumentsRemainProtected() throws {
        for (type, bought, excess, partial) in [("Stock", "0.0000009", "0.000001", "0.0000008"),
                                                 ("Crypto", "1", "1.0000001", "0.9999999"),
                                                 ("Forex", "1", "1.0000001", "0.9999999")] {
            var data = ledger(type)
            XCTAssertThrowsError(try data.apply(order(0, "SELL", "0.0000001"), at: now))
            try data.apply(order(0, "BUY", bought), at: now)
            XCTAssertThrowsError(try data.apply(order(1, "SELL", excess), at: now))
            try data.apply(order(1, "SELL", partial), at: now)
            let snapshot = data.snapshot(at: now)
            XCTAssertEqual(snapshot.holdings.first?.quantity, Decimal(string: "0.0000001"), type)
            XCTAssertThrowsError(try snapshot.deletion(accountID: "a"))
        }
    }

    func testWriteValidationRespectsLedgerPrecision() throws {
        let snapshot = ledger().snapshot(at: now)
        let valid = order(0, "BUY", "0.12345678")
        XCTAssertNoThrow(try valid.validate(in: snapshot, now: now, precision: .local))
        XCTAssertThrowsError(try valid.validate(in: snapshot, now: now, precision: .shared))
        XCTAssertThrowsError(try order(0, "BUY", "0.123456789").validate(in: snapshot, now: now))
    }

    func testBackdatedClosureCannotConsumeSharesNeededForLaterSale() throws {
        var data = ledger()
        try data.apply(order(0, "BUY", "1"), at: now)
        try data.apply(order(2, "SELL", "0.0000005"), at: now)
        let inserted = order(1, "SELL", "0.9999995")
        for asOf in [now.addingTimeInterval(-3600), now] {
            XCTAssertThrowsError(try inserted.validate(in: data.snapshot(at: asOf), now: asOf))
        }
    }

    func testImportedOversaleAtThresholdBlocksAccountRemovalButPermitsTradeCorrection() throws {
        var data = ledger()
        try data.apply(order(0, "BUY", "1"), at: now)
        // Imported records bypass the order form and must be verified independently.
        data.trades.append(.init(id: "imported", accountId: "a", assetId: "x", tradeType: "SELL",
                                 tradeTime: now, price: 10, quantity: Decimal(string: "1.000001")!))
        let snapshot = data.snapshot(at: now)
        XCTAssertTrue(snapshot.warnings.contains { $0.contains("超出持仓") })
        XCTAssertThrowsError(try snapshot.deletion(accountID: "a"))
        XCTAssertNoThrow(try snapshot.deletion(recordIDs: ["a-0", "imported"]))
        try data.delete(snapshot.deletion(recordIDs: ["imported"]), at: now)
        let fixed = data.snapshot(at: now)
        XCTAssertEqual(fixed.holdings.first?.quantity, 1)
        XCTAssertFalse(fixed.warningDetails?.contains { $0.kind == .oversold } == true)
    }

    func testBackdatingReservesAUsableBalanceBetweenTwoSmallSales() throws {
        var data = ledger()
        try data.apply(order(0, "BUY", "1"), at: now)
        try data.apply(order(1, "SELL", "0.0000003"), at: now)
        try data.apply(order(2, "SELL", "0.0000003"), at: now)
        let date = start.addingTimeInterval(1)
        let snapshot = data.snapshot(at: now)
        let limit = snapshot.availableToSell(accountID: "a", assetID: "x", at: date)
        XCTAssertEqual(limit, Decimal(string: "0.9999987"))
        try data.apply(.record(.init(id: "insert", accountID: "a", assetID: "x", tradeType: "SELL",
                                     tradeTime: date, quantity: limit, price: 10)), at: now)
        let final = data.snapshot(at: now)
        XCTAssertTrue(final.holdings.isEmpty)
        XCTAssertNoThrow(try final.deletion(accountID: "a"))
    }
}

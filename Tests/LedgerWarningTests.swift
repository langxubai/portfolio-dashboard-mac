import XCTest
@testable import FinanceCore

final class LedgerWarningTests: XCTestCase {
    private let start = LedgerDates.parse("2026-11-02T12:00:00Z")!
    private var end: Date { start.addingTimeInterval(3 * 86400) }

    private func trade(_ id: String, _ asset: String?, _ day: Int, _ side: String = "BUY",
                       units: Decimal = 1, account: String? = "a") -> LedgerData.Trade {
        .init(id: id, accountId: account, assetId: asset, tradeType: side,
              tradeTime: start.addingTimeInterval(Double(day * 86400)), price: 10, quantity: units)
    }

    private func quote(_ id: String, _ history: [String: Decimal], status: String = "ok") -> LedgerData.Quote {
        .init(assetId: id, source: "test", currentPrice: nil, quoteStatus: "pending",
              quoteAsOf: nil, quoteFetchedAt: nil, history: history, historyStatus: status)
    }

    private func snapshot(_ trades: [LedgerData.Trade], _ quotes: [LedgerData.Quote] = []) -> PortfolioSnapshot {
        LedgerData(accounts: [.init(id: "a", name: "甲"), .init(id: "b", name: "乙")],
                   assets: [.init(id: "x", symbol: "X", name: "测试股", assetType: "Stock", currency: "CNY"),
                            .init(id: "y", symbol: "Y", name: "测试基金", assetType: "FundCN", currency: "CNY"),
                            .init(id: "z", symbol: "Z", name: "美元股", assetType: "Stock", currency: "USD"),
                            .init(id: "m", symbol: "M", name: "手工", assetType: "Custom", currency: "CNY")],
                   trades: trades, manual: [], quotes: quotes, rates: []).snapshot(at: end)
    }

    func testOversoldUsesAccountBalanceAndIncludesClosedAndEmptyPositions() throws {
        let result = snapshot([trade("1", "x", 0, units: 2), trade("2", "x", 0, units: 10, account: "b"),
                               trade("3", "x", 1, "SELL", units: Decimal(string: "2.0009")!),
                               trade("4", "x", 2, "SELL"), trade("5", "x", 3, "SELL",
                                    units: Decimal(string: "10.00000099")!, account: "b")])
        XCTAssertTrue(result.holdings.isEmpty)
        let rows = try XCTUnwrap(result.warningDetails).filter { $0.kind == .oversold }
        XCTAssertEqual(rows.count, 2)
        XCTAssertTrue(rows.allSatisfy { $0.accountID == "a" && $0.assetID == "x" })
        XCTAssertTrue(rows.contains { $0.detail.contains("可用 2 ") && $0.detail.contains("超出 0.0009 ") })
        XCTAssertTrue(rows.contains { $0.detail.contains("可用 0 ") && $0.detail.contains("超出 1 ") })
    }

    func testCachedHistoryShowsLatestUsableDayPerTradedAsset() throws {
        let result = snapshot([trade("1", "x", 0), trade("2", "y", 0), trade("3", "x", 1, "SELL")],
                              [quote("x", ["2026-11-02": 2, "2026-11-03": 3, "2026-11-04": -1], status: "error"),
                               quote("y", ["2026-11-02": 4], status: "pending"),
                               quote("z", ["2026-11-01": 1], status: "error")])
        let cached = try XCTUnwrap(result.warningDetails).filter { $0.kind == .cachedHistory }
        XCTAssertEqual(cached.count, 2)
        XCTAssertTrue(cached.contains { $0.assetID == "x" && $0.detail.contains("2026-11-03") })
        XCTAssertTrue(cached.contains { $0.assetID == "y" && $0.detail.contains("2026-11-02") })
    }

    func testGapsIncludeAllAssetsAndDeduplicateTradeAndPositionOnTheSameDay() throws {
        let result = snapshot([trade("1", "x", 0), trade("2", "m", 0), trade("3", "z", 0),
                               trade("4", "z", 1, "SELL")], [quote("x", ["2026-11-04": 10])])
        let gaps = try XCTUnwrap(result.warningDetails).filter { $0.kind == .valuationGap }
        XCTAssertEqual(gaps.count, 3)
        let stock = try XCTUnwrap(gaps.first { $0.assetID == "x" }).detail
        XCTAssertTrue(stock.contains("2 个估值日") && stock.contains("缺历史价格"))
        let manual = try XCTUnwrap(gaps.first { $0.assetID == "m" }).detail
        XCTAssertTrue(manual.contains("3 个估值日") && manual.contains("缺手工价格"))
        let usd = try XCTUnwrap(gaps.first { $0.assetID == "z" }).detail
        XCTAssertTrue(usd.contains("2026-11-02 缺历史价格"))
        XCTAssertTrue(usd.contains("2026-11-03") && usd.contains("2 个估值日") && usd.contains("USD/CNY"))
        XCTAssertTrue(result.performance.isEmpty)
    }

    func testMissingLinksRetainKnownSideAndTransactionIdentifier() throws {
        let result = snapshot([trade("missing-asset", nil, 0), trade("missing-account", "x", 1, account: nil)])
        let rows = try XCTUnwrap(result.warningDetails).filter { $0.kind == .missingLink }
        XCTAssertEqual(rows.count, 2)
        XCTAssertTrue(rows.contains { $0.accountID == "a" && $0.detail.contains("missing-asset") })
        XCTAssertTrue(rows.contains { $0.assetID == "x" && $0.detail.contains("missing-account") })
        XCTAssertTrue(result.records.isEmpty)
    }

    func testLiveQuoteResolvesOnlyCurrentWarnings() throws {
        var result = snapshot([trade("1", "z", 0)])
        let previous = try XCTUnwrap(result.warningDetails)
        XCTAssertTrue(previous.contains { $0.kind == .missingPrice })
        XCTAssertTrue(previous.contains { $0.kind == .missingRate })
        result.holdings[0].price = 12
        result.holdings[0].fxToCNY = 7
        result.reconcileHoldingWarnings()
        XCTAssertEqual(result.warningDetails?.map(\.kind), [.valuationGap])
        XCTAssertEqual(result.warnings, [LedgerWarning.Kind.valuationGap.title])
    }

    func testSnapshotRoundTripAndLegacyTextOnlyWarnings() throws {
        var result = snapshot([trade("1", "z", 0)])
        let decoder = JSONDecoder(), encoder = JSONEncoder()
        let copy = try decoder.decode(PortfolioSnapshot.self, from: encoder.encode(result))
        XCTAssertEqual(copy.warningDetails, result.warningDetails)
        XCTAssertTrue(copy.warningDetails?.contains { $0.kind == .missingRate && $0.assetID == "z" } == true)
        result.warningDetails = nil
        let legacy = try decoder.decode(PortfolioSnapshot.self, from: encoder.encode(result))
        XCTAssertNil(legacy.warningDetails)
        XCTAssertEqual(legacy.warnings, result.warnings)
    }
}

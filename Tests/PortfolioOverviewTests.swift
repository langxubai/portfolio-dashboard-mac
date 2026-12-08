import Foundation
import XCTest
@testable import FinanceCore

final class PortfolioOverviewTests: XCTestCase {
    private let now = LedgerDates.parse("2026-11-04T12:00:00Z")!
    private let assets: [LedgerData.Asset] = [
        .init(id: "x", symbol: "X", name: "甲", assetType: "ETF", currency: "CNY"),
        .init(id: "y", symbol: "Y", name: "乙", assetType: "Stock", currency: "USD"),
        .init(id: "z", symbol: "Z", name: "丙", assetType: "Stock", currency: "CNY")
    ]

    private func trade(_ i: Int, _ kind: String, _ units: Decimal, _ price: Decimal,
                       asset: String = "x", account: String = "a") -> LedgerData.Trade {
        .init(id: "\(i)", accountId: account, assetId: asset, tradeType: kind,
              tradeTime: now.addingTimeInterval(Double(i - 100)), price: price, quantity: units)
    }

    private func snapshot(_ trades: [LedgerData.Trade], prices: [String: Decimal] = [:],
                          usd: Decimal? = nil) -> PortfolioSnapshot {
        let quotes = prices.map { id, price in
            LedgerData.Quote(assetId: id, source: "test", currentPrice: price, quoteStatus: "ok",
                             quoteAsOf: "2026-11-04T11:59:00Z", quoteFetchedAt: now,
                             history: [:], historyStatus: "ok")
        }
        let rates = usd.map { [LedgerData.Rate(pair: "USD/CNY", targetCurrency: "USD", baseCurrency: "CNY",
                                               rate: $0, status: "ok", asOf: "2026-11-04")] } ?? []
        return LedgerData(accounts: [.init(id: "a", name: "一"), .init(id: "b", name: "二")],
                          assets: assets, trades: trades, manual: [], quotes: quotes, rates: rates).snapshot(at: now)
    }

    func testExposureMergesAccountsAfterCostCalculationAndExcludesUnpricedCost() throws {
        var state = snapshot([
            trade(1, "BUY", 3, 10), trade(2, "BUY", 3, 20, account: "b"),
            trade(3, "SELL", 2, 16), trade(4, "BUY", 1, 100, asset: "y"),
            trade(5, "BUY", 100, 100, asset: "z")
        ], prices: ["x": 15, "y": 110], usd: 7)
        let result = state.overview
        XCTAssertEqual(result.assets.count, 2)
        let merged = try XCTUnwrap(result.assets.first { $0.id == "x" })
        XCTAssertEqual(merged.valueCNY, 60)
        XCTAssertEqual(merged.pnlCNY, -10)
        XCTAssertEqual(result.valueCNY, 830)
        XCTAssertEqual(result.unrealizedCNY, 60)
        XCTAssertEqual(try XCTUnwrap(result.currentReturn), 60.0 / 770, accuracy: 1e-10)
        XCTAssertEqual(result.realizedCNY, 12)
        XCTAssertEqual(try XCTUnwrap(result.realizedReturn), 0.6, accuracy: 1e-10)

        // A live price refresh must update the overview even without another ledger replay.
        let index = try XCTUnwrap(state.holdings.firstIndex { $0.assetID == "y" })
        state.holdings[index].price = 90
        XCTAssertEqual(state.overview.valueCNY, 690)
        XCTAssertEqual(state.overview.unrealizedCNY, -80)
        XCTAssertEqual(try XCTUnwrap(state.overview.currentReturn), -80.0 / 770, accuracy: 1e-10)
        XCTAssertEqual(state.overview.realizedCNY, 12)
    }

    func testTotalCombinesLiveAndRealizedOnlyWhenFullyValued() {
        let trades = [trade(1, "BUY", 10, 10), trade(2, "DIVIDEND", 10, 1), trade(3, "SELL", 4, 13)]
        XCTAssertEqual(snapshot(trades, prices: ["x": 9]).overview.totalProfitCNY, 16)
        XCTAssertNil(snapshot(trades).overview.totalProfitCNY)
        let closed = trades + [trade(4, "SELL", 6, 9)]
        XCTAssertEqual(snapshot(closed).overview.totalProfitCNY, 16)
        XCTAssertNil(snapshot(closed + [trade(5, "DIVIDEND", 1, 1, asset: "y")]).overview.totalProfitCNY)
    }

    func testPartialSalesUseCostAtEachSaleThenGiveEachAssetOneVote() throws {
        let result = snapshot([
            trade(1, "BUY", 10, 10), trade(2, "SELL", 5, 20),
            trade(3, "BUY", 5, 30), trade(4, "SELL", 10, 16),
            trade(5, "BUY", 1, 100, asset: "z"), trade(6, "SELL", 1, 90, asset: "z")
        ]).overview
        // X earned 50 on 50 and lost 40 on 200, or +4% overall. Z lost 10%.
        XCTAssertEqual(result.realizedCNY, 0)
        XCTAssertEqual(result.realizedAssetCount, 2)
        XCTAssertEqual(try XCTUnwrap(result.realizedReturn), -0.03, accuracy: 1e-10)
        XCTAssertNil(result.currentReturn)
        XCTAssertTrue(result.assets.isEmpty)
    }

    func testCashUsesPerShareDividendAndAverageCostAtEachDistribution() throws {
        let result = snapshot([
            trade(1, "BUY", 10, 10), trade(2, "DIVIDEND", 5, 1),
            trade(3, "BUY", 10, 30), trade(4, "DIVIDEND", 20, 1),
            trade(5, "SELL", 20, 22)
        ]).overview
        XCTAssertEqual(result.realizedCNY, 65)
        XCTAssertEqual(result.realizedAssetCount, 1)
        XCTAssertEqual(try XCTUnwrap(result.realizedReturn), 0.10 + 0.05 + 0.10, accuracy: 1e-10)
    }

    func testFreeSharesRealizeOnlyWhenSoldAtDilutedCost() throws {
        var trades = [trade(1, "BUY", 8, 10), trade(2, "SHARE_DIVIDEND", 2, 0)]
        let before = snapshot(trades, prices: ["x": 10]).overview
        XCTAssertEqual(before.realizedCNY, 0)
        XCTAssertNil(before.realizedReturn)
        XCTAssertEqual(before.unrealizedCNY, 20)
        trades.append(trade(3, "SELL", 4, 10))
        let after = snapshot(trades, prices: ["x": 10]).overview
        XCTAssertEqual(after.realizedCNY, 8)
        XCTAssertEqual(after.unrealizedCNY, 12)
        XCTAssertEqual(try XCTUnwrap(after.realizedReturn), 0.25, accuracy: 1e-10)
    }

    func testReinvestmentPaysDividendBeforeAddingCostAndShares() throws {
        var trades = [trade(1, "BUY", 8, 10), trade(2, "REINVEST", 2, 20)]
        let before = snapshot(trades, prices: ["x": 12]).overview
        XCTAssertEqual(before.realizedCNY, 40)
        XCTAssertEqual(try XCTUnwrap(before.realizedReturn), 0.5, accuracy: 1e-10)
        XCTAssertEqual(before.unrealizedCNY, 0)
        trades.append(trade(3, "SELL", 10, 18))
        let after = snapshot(trades).overview
        XCTAssertEqual(after.realizedCNY, 100)
        XCTAssertEqual(try XCTUnwrap(after.realizedReturn), 1.0, accuracy: 1e-10)
    }

    func testClosedForeignAssetUsesFXWithoutHoldingAndRetainsNativeReturnWhenMissing() throws {
        let trades = [trade(1, "BUY", 2, 10, asset: "y"), trade(2, "DIVIDEND", 2, 1, asset: "y"),
                      trade(3, "SELL", 2, 12, asset: "y")]
        let missing = snapshot(trades).overview
        XCTAssertNil(missing.realizedCNY)
        XCTAssertEqual(missing.missingRealizedFX, ["USD"])
        XCTAssertEqual(try XCTUnwrap(missing.realizedReturn), 0.3, accuracy: 1e-10)
        let converted = snapshot(trades, usd: 7).overview
        XCTAssertEqual(converted.realizedCNY, 42)
        XCTAssertTrue(converted.missingRealizedFX.isEmpty)
        XCTAssertEqual(try XCTUnwrap(converted.realizedReturn), 0.3, accuracy: 1e-10)
    }

    func testDistributionAcrossAccountsIsOnePayoutAndSuccessivePayoutsAccumulate() throws {
        let result = snapshot([trade(1, "BUY", 10, 10), trade(2, "BUY", 5, 20, account: "b"),
                               trade(3, "DIVIDEND", 10, 1), trade(4, "DIVIDEND", 5, 1, account: "b"),
                               trade(5, "DIVIDEND", 10, 2)]).overview
        XCTAssertEqual(result.realizedCNY, 35)
        XCTAssertEqual(result.realizedAssetCount, 1)
        XCTAssertEqual(try XCTUnwrap(result.realizedReturn), 15.0 / 200 + 20.0 / 100, accuracy: 1e-10)
    }

    func testClosedPositionCanBeRevaluedAfterSnapshotRoundTrip() throws {
        let original = snapshot([trade(1, "BUY", 10, 30, asset: "y"), trade(2, "SELL", 10, 31, asset: "y")])
        var copy = try JSONDecoder().decode(PortfolioSnapshot.self, from: JSONEncoder().encode(original))
        XCTAssertNil(copy.overview.realizedCNY)
        copy.updateRates(["USD": 7])
        XCTAssertEqual(copy.overview.realizedCNY, 70)
        XCTAssertTrue(copy.holdings.isEmpty)
        XCTAssertTrue(copy.overview.missingRealizedFX.isEmpty)
        XCTAssertEqual(try XCTUnwrap(copy.overview.realizedReturn), 1.0 / 30, accuracy: 1e-10)
    }

    func testNoCostDoesNotInventPercentageOrDiluteOtherAssets() throws {
        let free = [trade(1, "SHARE_DIVIDEND", 3, 0), trade(2, "SELL", 3, 15)]
        let alone = snapshot(free).overview
        XCTAssertEqual(alone.realizedCNY, 45)
        XCTAssertNil(alone.realizedReturn)
        XCTAssertEqual(alone.unpricedReturnCount, 1)
        let mixed = snapshot(free + [trade(3, "BUY", 2, 10, asset: "z"),
                                     trade(4, "SELL", 2, 9, asset: "z")]).overview
        XCTAssertEqual(mixed.realizedCNY, 43)
        XCTAssertEqual(try XCTUnwrap(mixed.realizedReturn), -0.1, accuracy: 1e-10)
    }

    func testZeroOpeningSurvivesPaidTopUpPartialSaleAndReinvestment() throws {
        let trades = [trade(1, "BUY", 9, 0), trade(2, "BUY", 1, 20), trade(3, "SELL", 4, 12),
                      trade(4, "DIVIDEND", 6, 1), trade(5, "REINVEST", 2, 10)]
        let open = snapshot(trades, prices: ["x": 10])
        XCTAssertEqual(open.holdings.first?.quantity, 8)
        XCTAssertEqual(open.holdings.first?.averageCost, 4)
        XCTAssertEqual(open.overview.realizedCNY, 66)
        XCTAssertEqual(open.overview.unrealizedCNY, 48)
        XCTAssertNil(open.overview.realizedReturn)

        let closed = snapshot(trades + [trade(6, "SELL", 8, 10)])
        let row = try XCTUnwrap(closed.realizedResults?.first)
        XCTAssertEqual(row.profit, 114)
        XCTAssertEqual(closed.overview.totalProfitCNY, 114)
        XCTAssertEqual(row.zeroOpeningCount, 4)
        XCTAssertEqual(row.missingCostCount, 4)
        XCTAssertNil(row.saleRate)
        XCTAssertNil(row.dividendRate)
        XCTAssertNil(row.rate)
        XCTAssertEqual(closed.overview.realizedAssetCount, 0)
    }

    func testPaidCyclesBeforeAndAfterFreeOpeningKeepTheirOwnBases() throws {
        let state = snapshot([
            trade(1, "BUY", 2, 10), trade(2, "SELL", 2, 15),
            trade(3, "BUY", 3, 0), trade(4, "BUY", 1, 20), trade(5, "SELL", 4, 10),
            trade(6, "BUY", 3, 20), trade(7, "DIVIDEND", 3, 1), trade(8, "SELL", 3, 18)
        ])
        // All profit counts. Only the two paid cycles contribute (10 - 6) / (20 + 60) and 1 / 20.
        let row = try XCTUnwrap(state.realizedResults?.first)
        XCTAssertEqual(row.profit, 27)
        XCTAssertEqual(row.zeroOpeningCount, 1)
        XCTAssertEqual(row.saleRate, Decimal(5) / 100)
        XCTAssertEqual(row.dividendRate, Decimal(5) / 100)
        XCTAssertEqual(row.rate, Decimal(1) / 10)
        XCTAssertEqual(state.overview.realizedAssetCount, 1)
    }

    func testFreeOpeningCannotContaminateAnotherAccountOrAsset() throws {
        let result = snapshot([
            trade(1, "BUY", 4, 0), trade(2, "BUY", 1, 5),
            trade(3, "BUY", 2, 20, account: "b"), trade(4, "BUY", 1, 10, asset: "z"),
            trade(5, "DIVIDEND", 5, 1), trade(6, "DIVIDEND", 2, 1, account: "b"),
            trade(7, "SELL", 2, 22, account: "b"), trade(8, "SELL", 1, 9, asset: "z"),
            trade(9, "SELL", 5, 4)
        ]).overview
        XCTAssertEqual(result.realizedCNY, 25)
        XCTAssertEqual(result.unpricedReturnCount, 2)
        XCTAssertEqual(result.realizedAssetCount, 2)
        XCTAssertEqual(try XCTUnwrap(result.realizedReturn), (0.15 - 0.10) / 2, accuracy: 1e-10)
    }

    func testDustCloseResetsFreeOpeningAndOnlyValidAssetVotes() throws {
        let nearOne = Decimal(99_999_999) / 100_000_000
        let result = snapshot([
            trade(1, "BUY", 1, 0), trade(2, "SELL", nearOne, 10),
            trade(3, "BUY", 5, 10), trade(4, "SELL", 5, 12),
            trade(5, "BUY", 9, 0, asset: "z"), trade(6, "BUY", 1, 10, asset: "z"),
            trade(7, "SELL", 10, 10, asset: "z")
        ]).overview
        XCTAssertEqual(result.realizedCNY, nearOne * 10 + 100)
        XCTAssertEqual(result.realizedAssetCount, 1)
        XCTAssertEqual(result.unpricedReturnCount, 2)
        XCTAssertEqual(try XCTUnwrap(result.realizedReturn), 0.2, accuracy: 1e-10)
    }

    func testPositiveOpeningAndLaterFreeSharesAreNotExcludedByReturnMagnitude() throws {
        let tiny = Decimal(1) / 10_000
        let state = snapshot([trade(1, "BUY", 1, tiny), trade(2, "SHARE_DIVIDEND", 1, 0),
                              trade(3, "SELL", 2, 1)])
        let row = try XCTUnwrap(state.realizedResults?.first)
        XCTAssertEqual(row.missingCostCount, 0)
        XCTAssertEqual(row.saleRate, 19_999)
        XCTAssertEqual(state.overview.realizedAssetCount, 1)
    }

    func testZeroOpeningKeepsOriginalTypeAndDoesNotDependOnHowTheSharesWereLabeled() throws {
        for kind in ["GIFT", "SHARE_DIVIDEND", "BUY"] {
            let saved = snapshot([
                trade(1, kind, 99, 0, asset: "z"), trade(2, "DIVIDEND", 99, 1, asset: "z"),
                trade(3, "BUY", 1, 50, asset: "z"), trade(4, "SELL", 100, 60, asset: "z"),
                trade(5, "BUY", 2, 10), trade(6, "SELL", 2, 11)
            ])
            let copy = try JSONDecoder().decode(PortfolioSnapshot.self, from: JSONEncoder().encode(saved))
            XCTAssertEqual(copy.records.last?.tradeType, kind)
            let details = copy.overview.realizedLines
            XCTAssertEqual(details.map(\.id), ["z", "x"])
            let first = try XCTUnwrap(details.first?.result)
            XCTAssertEqual(first.zeroOpeningCount, 2)
            XCTAssertEqual(first.profit, 6049)
            XCTAssertNil(first.rate)
            XCTAssertEqual(copy.overview.realizedAssetCount, 1)
            XCTAssertEqual(try XCTUnwrap(copy.overview.realizedReturn), 0.1, accuracy: 1e-10)
        }
    }

    func testOversoldSharesAndFutureDividendsDoNotGenerateProceeds() throws {
        let result = snapshot([trade(1, "BUY", 3, 10), trade(2, "SELL", 5, 12),
                               trade(3, "SELL", 1, 15), trade(101, "DIVIDEND", 3, 10)]).overview
        XCTAssertEqual(result.realizedCNY, 6)
        XCTAssertEqual(try XCTUnwrap(result.realizedReturn), 0.2, accuracy: 1e-10)
    }
}

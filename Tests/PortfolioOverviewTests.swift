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

    func testPartialSalesUseCostAtEachSaleAndAcrossAssets() throws {
        let result = snapshot([
            trade(1, "BUY", 10, 10), trade(2, "SELL", 5, 20),
            trade(3, "BUY", 5, 30), trade(4, "SELL", 10, 16),
            trade(5, "BUY", 1, 100, asset: "z"), trade(6, "SELL", 1, 90, asset: "z")
        ]).overview
        // X earned 50 on 50 and lost 40 on 200, or +4% overall. Z lost 10%.
        XCTAssertEqual(result.realizedCNY, 0)
        XCTAssertEqual(result.realizedAssetCount, 2)
        XCTAssertEqual(result.realizedLines.map { $0.result.returnBasis }, [250, 100])
        XCTAssertEqual(try XCTUnwrap(result.realizedReturn), 0, accuracy: 1e-10)
        XCTAssertNil(result.currentReturn)
        XCTAssertTrue(result.assets.isEmpty)
    }

    func testSaleAndDividendAreAdditiveWithinAssetButBothCostsWeightThatAsset() throws {
        let trades = [trade(1, "BUY", 10, 100), trade(2, "DIVIDEND", 10, 5), trade(3, "SELL", 10, 110)]
        let single = snapshot(trades).overview
        let asset = try XCTUnwrap(single.realizedLines.first?.result)
        XCTAssertEqual(asset.profit, 150)
        XCTAssertEqual(asset.saleRate, Decimal(10) / 100)
        XCTAssertEqual(asset.dividendRate, Decimal(5) / 100)
        XCTAssertEqual(asset.rate, Decimal(15) / 100)
        XCTAssertEqual(asset.returnBasis, 2_000)
        XCTAssertEqual(try XCTUnwrap(single.realizedReturn), 0.15, accuracy: 1e-10)

        let combined = snapshot(trades + [trade(4, "BUY", 10, 100, asset: "z"),
                                          trade(5, "SELL", 10, 90, asset: "z")]).overview
        XCTAssertEqual(combined.realizedCNY, 50)
        XCTAssertEqual(try XCTUnwrap(combined.realizedReturn), (0.15 * 2_000 - 0.10 * 1_000) / 3_000,
                       accuracy: 1e-10)
    }

    func testLargeAndSmallPositionsWeightGainsByCostNotSaleProceeds() throws {
        let totals = snapshot([
            trade(1, "BUY", 90, 100), trade(2, "SELL", 90, 110),
            trade(3, "BUY", 10, 100, asset: "z"), trade(4, "SELL", 10, 50, asset: "z")
        ]).overview
        XCTAssertEqual(totals.realizedCNY, 400)
        XCTAssertEqual(try XCTUnwrap(totals.realizedReturn), 0.04, accuracy: 1e-10)
    }

    func testForeignSaleAndPartialLocalDividendReweightWhenRatesRefresh() throws {
        let saved = snapshot([
            trade(1, "BUY", 100, 10), trade(2, "DIVIDEND", 10, 1),
            trade(3, "BUY", 2, 25, asset: "y"), trade(4, "SELL", 2, 20, asset: "y")
        ])
        var copy = try JSONDecoder().decode(PortfolioSnapshot.self, from: JSONEncoder().encode(saved))
        XCTAssertEqual(copy.overview.realizedLines.map { $0.result.returnBasis }, [100, 50])
        XCTAssertEqual(copy.overview.realizedCNY, 10)
        XCTAssertTrue(copy.overview.realizedWeightUnavailable)
        XCTAssertNil(copy.overview.realizedReturn)
        copy.updateRates(["USD": 7])
        XCTAssertFalse(copy.overview.realizedWeightUnavailable)
        XCTAssertEqual(try XCTUnwrap(copy.overview.realizedReturn), -60.0 / 450, accuracy: 1e-10)
        copy.updateRates(["USD": 6])
        XCTAssertEqual(try XCTUnwrap(copy.overview.realizedReturn), -50.0 / 400, accuracy: 1e-10)
    }

    func testOldSnapshotWithoutBasisDoesNotFallBackToEqualWeight() throws {
        let current = snapshot([trade(1, "BUY", 10, 10), trade(2, "SELL", 10, 12)])
        var json = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(current)) as? [String: Any])
        var rows = try XCTUnwrap(json["realizedResults"] as? [[String: Any]])
        rows[0].removeValue(forKey: "returnBasis")
        json["realizedResults"] = rows
        let old = try JSONDecoder().decode(PortfolioSnapshot.self, from: JSONSerialization.data(withJSONObject: json))
        XCTAssertEqual(old.overview.realizedCNY, 20)
        XCTAssertTrue(old.overview.realizedWeightUnavailable)
        XCTAssertNil(old.overview.realizedReturn)
    }

    func testCashUsesPerShareDividendAndAverageCostAtEachDistribution() throws {
        let result = snapshot([
            trade(1, "BUY", 10, 10), trade(2, "DIVIDEND", 5, 1),
            trade(3, "BUY", 10, 30), trade(4, "DIVIDEND", 20, 1),
            trade(5, "SELL", 20, 22)
        ]).overview
        XCTAssertEqual(result.realizedCNY, 65)
        XCTAssertEqual(result.realizedLines.first?.result.returnBasis, 850)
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
        XCTAssertEqual(before.realizedLines.first?.result.returnBasis, 80)
        XCTAssertEqual(try XCTUnwrap(before.realizedReturn), 0.5, accuracy: 1e-10)
        XCTAssertEqual(before.unrealizedCNY, 0)
        trades.append(trade(3, "SELL", 10, 18))
        let after = snapshot(trades).overview
        XCTAssertEqual(after.realizedCNY, 100)
        XCTAssertEqual(after.realizedLines.first?.result.returnBasis, 200)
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
        XCTAssertEqual(result.realizedLines.first?.result.returnBasis, 300)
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

    func testMixedReinvestmentUsesPreBuySplitAndAddsAllNewSharesToPaidUnits() throws {
        let trades = [trade(1, "BUY", 9, 0), trade(2, "BUY", 1, 20), trade(3, "SELL", 4, 12),
                      trade(4, "DIVIDEND", 6, 1), trade(5, "REINVEST", 2, 10)]
        let open = snapshot(trades, prices: ["x": 10])
        XCTAssertEqual(open.holdings.first?.quantity, 8)
        XCTAssertEqual(open.holdings.first?.averageCost, 4)
        XCTAssertEqual(open.overview.realizedCNY, 66)
        XCTAssertEqual(open.overview.unrealizedCNY, 48)
        // Sale released 0.4 paid units for 4.8 on 8 cost. Only 10% of each
        // distribution is attributable to the remaining 0.6 paid units.
        XCTAssertEqual(try XCTUnwrap(open.overview.realizedReturn), -0.4 + 0.05 + 2.0 / 12, accuracy: 1e-10)

        let closed = snapshot(trades + [trade(6, "SELL", 8, 10)])
        let row = try XCTUnwrap(closed.realizedResults?.first)
        XCTAssertEqual(row.profit, 114)
        XCTAssertEqual(row.returnBasis, 8 + 12 + 12 + 32)
        XCTAssertEqual(closed.overview.totalProfitCNY, 114)
        // 2.6 paid units remain with 32 cost. Both sales together earned
        // 4.8 + 26 - 40 on the paid side, while all 114 count as money.
        XCTAssertEqual(row.mixedCount, 4)
        XCTAssertEqual(row.paidProfit, -Decimal(66) / 10) // -9.2 in sales plus 0.6 and 2 in dividends.
        XCTAssertEqual(row.profit - (try XCTUnwrap(row.paidProfit)), Decimal(1206) / 10)
        XCTAssertEqual(row.missingCostCount, 0)
        XCTAssertEqual(row.saleRate, -Decimal(23) / 100)
        let dividends = try XCTUnwrap(row.dividendRate)
        XCTAssertEqual(NSDecimalNumber(decimal: dividends).doubleValue, 0.05 + 2.0 / 12, accuracy: 1e-10)
        XCTAssertEqual(try XCTUnwrap(closed.overview.realizedReturn), -0.23 + 0.05 + 2.0 / 12, accuracy: 1e-10)
        XCTAssertEqual(closed.overview.realizedAssetCount, 1)
    }

    func testPaidCyclesBeforeAndAfterFreeOpeningKeepTheirOwnBases() throws {
        let state = snapshot([
            trade(1, "BUY", 2, 10), trade(2, "SELL", 2, 15),
            trade(3, "BUY", 3, 0), trade(4, "BUY", 1, 20), trade(5, "SELL", 4, 10),
            trade(6, "BUY", 3, 20), trade(7, "DIVIDEND", 3, 1), trade(8, "SELL", 3, 18)
        ])
        // Both fully paid cycles and the paid part of the middle cycle:
        // (10 - 10 - 6) / (20 + 20 + 60), plus the latest payout of 1 / 20.
        let row = try XCTUnwrap(state.realizedResults?.first)
        XCTAssertEqual(row.profit, 27)
        XCTAssertEqual(row.mixedCount, 1)
        XCTAssertEqual(row.missingCostCount, 0)
        XCTAssertEqual(row.saleRate, -Decimal(6) / 100)
        XCTAssertEqual(row.dividendRate, Decimal(5) / 100)
        XCTAssertEqual(row.rate, -Decimal(1) / 100)
        XCTAssertEqual(state.overview.realizedAssetCount, 1)
    }

    func testFreeOpeningCannotContaminateAnotherAccountOrAsset() throws {
        let result = snapshot([
            trade(1, "BUY", 4, 0), trade(2, "BUY", 1, 5),
            trade(3, "BUY", 2, 20, account: "b"), trade(4, "BUY", 1, 10, asset: "z"),
            trade(5, "DIVIDEND", 2, 1), trade(6, "DIVIDEND", 2, 1, account: "b"),
            trade(7, "SELL", 2, 22, account: "b"), trade(8, "SELL", 1, 9, asset: "z"),
            trade(9, "SELL", 5, 4)
        ]).overview
        // A has 0.4 paid units eligible for this payout. B adds 2 units
        // at a different cost. X has 45 of sale basis and 42 of dividend basis.
        XCTAssertEqual(result.realizedCNY, 22)
        XCTAssertEqual(result.unpricedReturnCount, 0)
        XCTAssertEqual(result.realizedAssetCount, 2)
        let xRate = (4.0 - 1) / 45 + (0.4 + 2) / 42
        XCTAssertEqual(try XCTUnwrap(result.realizedReturn), (xRate * 87 - 1) / 97, accuracy: 1e-10)
    }

    func testDustCloseResetsFreeSharesAndPaidBreakEvenRetainsCostWeight() throws {
        let nearOne = Decimal(99_999_999) / 100_000_000
        let result = snapshot([
            trade(1, "BUY", 1, 0), trade(2, "SELL", nearOne, 10),
            trade(3, "BUY", 5, 10), trade(4, "SELL", 5, 12),
            trade(5, "BUY", 9, 0, asset: "z"), trade(6, "BUY", 1, 10, asset: "z"),
            trade(7, "SELL", 10, 10, asset: "z")
        ]).overview
        XCTAssertEqual(result.realizedCNY, nearOne * 10 + 100)
        XCTAssertEqual(result.realizedAssetCount, 2)
        XCTAssertEqual(result.unpricedReturnCount, 1)
        XCTAssertEqual(try XCTUnwrap(result.realizedReturn), 10.0 / 60, accuracy: 1e-10)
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
            XCTAssertEqual(first.zeroOpeningCount, 1)
            XCTAssertEqual(first.missingCostCount, 1)
            XCTAssertEqual(first.mixedCount, 1)
            XCTAssertEqual(first.profit, 6049)
            XCTAssertEqual(first.paidProfit, 10)
            XCTAssertNil(first.dividendRate)
            XCTAssertEqual(first.rate, Decimal(1) / 5)
            XCTAssertEqual(copy.overview.realizedAssetCount, 2)
            XCTAssertEqual(try XCTUnwrap(copy.overview.realizedReturn), 12.0 / 70, accuracy: 1e-10)
        }
    }

    func testHalfSaleSplitsOddShareProportionallyRegardlessOfGiftOrder() throws {
        for kind in ["GIFT", "BUY"] {
            for giftFirst in [false, true] {
                let trades = [
                    giftFirst ? trade(1, kind, 1, 0) : trade(1, "BUY", 99, 100),
                    giftFirst ? trade(2, "BUY", 99, 100) : trade(2, kind, 1, 0),
                    trade(3, "SELL", 50, 120)
                ]
                let half = snapshot(trades, prices: ["x": 120])
                XCTAssertEqual(half.holdings.first?.averageCost, 99)
                XCTAssertEqual(half.holdings.first?.quantity, 50)
                XCTAssertEqual(half.overview.realizedCNY, 1050)
                XCTAssertEqual(half.overview.unrealizedCNY, 1050)
                XCTAssertEqual(try XCTUnwrap(half.overview.realizedReturn), 0.2, accuracy: 1e-10)
                let all = snapshot(trades + [trade(4, "SELL", 50, 120)]).overview
                XCTAssertEqual(all.realizedCNY, 2100)
                XCTAssertEqual(all.realizedLines.first?.result.paidProfit, 1980)
                XCTAssertEqual(try XCTUnwrap(all.realizedReturn), 0.2, accuracy: 1e-10)
            }
        }
    }

    func testAllocationPreservesFractionsSmallerThanInputPrecision() throws {
        let unit = Decimal(1) / 100_000_000
        let trades = [trade(1, "GIFT", 1 - unit, 0), trade(2, "BUY", unit, 20),
                      trade(3, "SELL", Decimal(1) / 2, 25)]
        // Each sale contains just 0.000000005 paid units. Rounding either
        // allocation to an eight-place order would lose the cost split.
        let half = snapshot(trades).overview
        XCTAssertEqual(try XCTUnwrap(half.realizedReturn), 0.25, accuracy: 1e-10)
        let all = snapshot(trades + [trade(4, "SELL", Decimal(1) / 2, 15)]).overview
        XCTAssertEqual(all.realizedCNY, 20 - 20 * unit)
        XCTAssertEqual(try XCTUnwrap(all.realizedReturn), 0, accuracy: 1e-10)
    }

    func testPartialSaleThenTopUpReweightsRemainingPaidUnits() throws {
        let trades = [trade(1, "GIFT", 4, 0), trade(2, "BUY", 6, 10), trade(3, "SELL", 5, 14),
                      trade(4, "BUY", 3, 30)]
        let open = snapshot(trades, prices: ["x": 18])
        XCTAssertEqual(open.holdings.first?.quantity, 8)
        XCTAssertEqual(open.holdings.first?.averageCost, 15)
        XCTAssertEqual(try XCTUnwrap(open.overview.realizedReturn), 0.4, accuracy: 1e-10)
        // Sale one earned 12 on 3 paid units. Sale two loses 12 on 6 paid units.
        let closed = snapshot(trades + [trade(5, "SELL", 8, 18)]).overview
        XCTAssertEqual(closed.realizedCNY, 64)
        XCTAssertEqual(try XCTUnwrap(closed.realizedReturn), 0, accuracy: 1e-10)
    }

    func testStockDividendExpandsBothBucketsAndDilutesPaidBasis() throws {
        let state = snapshot([trade(1, "BUY", 4, 10), trade(2, "GIFT", 4, 0),
                              trade(3, "SHARE_DIVIDEND", 8, 0), trade(4, "DIVIDEND", 4, 1),
                              trade(5, "SELL", 16, 6)])
        // 8 paid units at 5 each. The partial payout includes 2 of those units.
        let row = try XCTUnwrap(state.realizedResults?.first)
        XCTAssertEqual(row.profit, 60)
        XCTAssertEqual(row.returnBasis, 50)
        XCTAssertEqual(row.saleRate, Decimal(1) / 5)
        XCTAssertEqual(row.dividendRate, Decimal(1) / 5)
        XCTAssertEqual(row.mixedCount, 2)
        XCTAssertEqual(row.missingCostCount, 0)
    }

    func testReinvestmentFromPureGiftMakesPaidSharesOnlyAfterPayout() throws {
        let trades = [trade(1, "GIFT", 10, 0), trade(2, "REINVEST", 1, 10)]
        let open = snapshot(trades).overview
        XCTAssertEqual(open.realizedCNY, 10)
        XCTAssertNil(open.realizedReturn)
        let closed = snapshot(trades + [trade(3, "SELL", 11, 12)])
        let row = try XCTUnwrap(closed.realizedResults?.first)
        XCTAssertEqual(row.profit, 132)
        XCTAssertEqual(row.missingCostCount, 1)
        XCTAssertEqual(row.mixedCount, 1)
        XCTAssertNil(row.dividendRate)
        XCTAssertEqual(try XCTUnwrap(closed.overview.realizedReturn), 0.2, accuracy: 1e-10)
    }

    func testMixedOversaleCapsBothProceedsAndAllocationAtActualHoldings() throws {
        let state = snapshot([trade(1, "BUY", 3, 10), trade(2, "GIFT", 2, 0), trade(3, "SELL", 7, 12)])
        let row = try XCTUnwrap(state.realizedResults?.first)
        XCTAssertTrue(state.holdings.isEmpty)
        XCTAssertTrue(state.warningDetails?.contains { $0.kind == .oversold } == true)
        XCTAssertEqual(row.profit, 30)
        XCTAssertEqual(row.returnBasis, 30)
        XCTAssertEqual(row.paidProfit, 6)
        XCTAssertEqual(row.saleRate, Decimal(1) / 5)
    }

    func testOversoldSharesAndFutureDividendsDoNotGenerateProceeds() throws {
        let result = snapshot([trade(1, "BUY", 3, 10), trade(2, "SELL", 5, 12),
                               trade(3, "SELL", 1, 15), trade(101, "DIVIDEND", 3, 10)]).overview
        XCTAssertEqual(result.realizedCNY, 6)
        XCTAssertEqual(try XCTUnwrap(result.realizedReturn), 0.2, accuracy: 1e-10)
    }
}

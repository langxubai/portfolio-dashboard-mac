import Foundation

/// Native-currency totals survive quote and FX refreshes, including after a full sale.
struct RealizedResult: Codable {
    let currency: String
    let profit: Decimal
    let rate: Decimal?
    let missingCostCount: Int
}

/// Accumulate while the pre-trade quantity and moving cost are still known.
/// Each asset gets a single vote, even when held in several accounts.
struct RealizedAsset {
    private var profit: Decimal = 0
    private var soldCost: Decimal = 0
    private var saleProfit: Decimal = 0
    private var missingCostCount = 0
    private struct Distribution {
        var income: Decimal = 0
        var basis: Decimal = 0
    }
    // Pool the same payout across accounts, but keep successive payouts additive.
    private var payouts: [String: Distribution] = [:]
    private var paidCount: [String: Int] = [:]

    mutating func sale(proceeds: Decimal, cost: Decimal) {
        profit += proceeds - cost
        guard cost > 0 else { missingCostCount += 1; return }
        soldCost += cost
        saleProfit += proceeds - cost
    }

    mutating func dividend(_ amount: Decimal, basis: Decimal, day: String, accountID: String) {
        profit += amount
        let key = day + "/" + accountID
        let index = paidCount[key, default: 0]
        paidCount[key] = index + 1
        guard basis > 0 else { missingCostCount += 1; return }
        let event = day + "/" + String(index)
        payouts[event, default: Distribution()].income += amount
        payouts[event, default: Distribution()].basis += basis
    }

    func result(currency: String) -> RealizedResult {
        var rate: Decimal? = soldCost > 0 ? saleProfit / soldCost : nil
        for key in payouts.keys.sorted() {
            guard let event = payouts[key], event.basis > 0 else { continue }
            rate = (rate ?? 0) + event.income / event.basis
        }
        return RealizedResult(currency: currency, profit: profit, rate: rate, missingCostCount: missingCostCount)
    }
}

struct AssetExposure: Identifiable {
    let id: String
    let symbol: String
    let name: String
    var valueCNY: Decimal = 0
    var pnlCNY: Decimal = 0
}

struct PortfolioOverview {
    let valueCNY: Decimal?
    let unrealizedCNY: Decimal?
    let currentReturn: Double?
    let totalProfitCNY: Decimal?
    let realizedCNY: Decimal?
    let realizedReturn: Double?
    let realizedAssetCount: Int
    let missingRealizedFX: [String]
    let unpricedReturnCount: Int
    let assets: [AssetExposure]

    init(_ snapshot: PortfolioSnapshot) {
        var byAsset: [String: AssetExposure] = [:]
        var pricedCount = 0
        var value: Decimal = 0, gain: Decimal = 0, cost: Decimal = 0
        for row in snapshot.holdings {
            guard let price = row.price, price >= 0, let fx = row.fxToCNY, fx > 0,
                  let market = row.valueCNY, let pnl = row.pnlCNY else { continue }
            var asset = byAsset[row.assetID] ?? AssetExposure(id: row.assetID, symbol: row.symbol, name: row.name)
            asset.valueCNY += market
            asset.pnlCNY += pnl
            byAsset[row.assetID] = asset
            pricedCount += 1
            value += market
            gain += pnl
            cost += row.quantity * row.averageCost * fx
        }
        assets = byAsset.values.sorted {
            $0.valueCNY == $1.valueCNY ? $0.id < $1.id : $0.valueCNY > $1.valueCNY
        }
        valueCNY = assets.isEmpty ? nil : value
        unrealizedCNY = assets.isEmpty ? nil : gain
        currentReturn = cost > 0 ? NSDecimalNumber(decimal: gain / cost).doubleValue : nil

        let results = snapshot.realizedResults ?? []
        var converted: Decimal = 0, sum: Decimal = 0
        var missing = Set<String>()
        var valued = 0, votes = 0, skipped = 0
        for result in results {
            if let fx = result.currency == "CNY" ? 1 : snapshot.ratesToCNY?[result.currency], fx > 0 {
                converted += result.profit * fx
                valued += 1
            } else {
                missing.insert(result.currency)
            }
            if let rate = result.rate { sum += rate; votes += 1 }
            skipped += result.missingCostCount
        }
        realizedCNY = snapshot.realizedResults == nil || (!results.isEmpty && valued == 0) ? nil : converted
        // Only display a total when both sides are complete. A fully closed
        // portfolio has no unrealized profit and can still have realized gains.
        totalProfitCNY = pricedCount == snapshot.holdings.count && missing.isEmpty
            && (pricedCount > 0 || !results.isEmpty) ? realizedCNY.map { $0 + gain } : nil
        realizedReturn = votes > 0 ? NSDecimalNumber(decimal: sum / Decimal(votes)).doubleValue : nil
        realizedAssetCount = votes
        missingRealizedFX = missing.sorted()
        unpricedReturnCount = skipped
    }
}

extension PortfolioSnapshot {
    var overview: PortfolioOverview { PortfolioOverview(self) }

    mutating func updateRates(_ rates: [String: Decimal]) {
        let valid = rates.filter { $0.key != "CNY" && $0.value.isFinite && $0.value > 0 }
        ratesToCNY = (ratesToCNY ?? [:]).merging(valid) { _, fresh in fresh }
        for i in holdings.indices {
            if let rate = valid[holdings[i].currency] { holdings[i].fxToCNY = rate }
        }
    }
}

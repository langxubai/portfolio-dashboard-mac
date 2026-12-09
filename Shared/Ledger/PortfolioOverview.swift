import Foundation

/// Native-currency totals survive quote and FX refreshes, including after a full sale.
struct RealizedResult: Codable {
    let currency: String
    let profit: Decimal
    let rate: Decimal?
    let missingCostCount: Int
    // Optional for snapshots created before per-asset details were available.
    let assetID: String?
    let saleRate: Decimal?
    let dividendRate: Decimal?
    // Retain the older snapshot key for events entirely without paid units.
    let zeroOpeningCount: Int?
    let mixedCount: Int?
    let paidProfit: Decimal?
    // Native currency. Older snapshots lack the amounts needed to weight returns.
    let returnBasis: Decimal?

    var hasSplit: Bool { missingCostCount > 0 || (mixedCount ?? 0) > 0 }
}

struct RealizedLine: Identifiable {
    let asset: LedgerAsset
    let result: RealizedResult
    var id: String { asset.id }
}

/// Accumulate while the pre-trade quantity and moving cost are still known.
/// Accumulate eligible sale and distribution costs across accounts in the asset currency.
struct RealizedAsset {
    private var profit: Decimal = 0
    private var soldCost: Decimal = 0
    private var saleProfit: Decimal = 0
    private var missingCostCount = 0
    private var zeroOpeningCount = 0
    private var mixedCount = 0
    private struct Distribution {
        var income: Decimal = 0
        var basis: Decimal = 0
    }
    // Pool the same payout across accounts, but keep successive payouts additive.
    private var payouts: [String: Distribution] = [:]
    private var paidCount: [String: Int] = [:]

    /// The amount always includes the whole event. Returns use only proceeds
    /// from paid shares and the cost attributable to those shares.
    private mutating func paidIncome(_ amount: Decimal, basis: Decimal, lot: LedgerData.Lot) -> Decimal? {
        guard basis > 0, lot.paidQuantity > 0 else {
            missingCostCount += 1
            if lot.quantity > 0 && lot.paidQuantity == 0 { zeroOpeningCount += 1 }
            return nil
        }
        if lot.paidQuantity < lot.quantity { mixedCount += 1 }
        return lot.paidPart(of: amount)
    }

    mutating func sale(proceeds: Decimal, cost: Decimal, lot: LedgerData.Lot) {
        profit += proceeds - cost
        guard let paid = paidIncome(proceeds, basis: cost, lot: lot) else { return }
        soldCost += cost
        saleProfit += paid - cost
    }

    mutating func dividend(_ amount: Decimal, basis: Decimal, day: String, accountID: String,
                           lot: LedgerData.Lot) {
        profit += amount
        let key = day + "/" + accountID
        let index = paidCount[key, default: 0]
        paidCount[key] = index + 1
        guard let paid = paidIncome(amount, basis: basis, lot: lot) else { return }
        let event = day + "/" + String(index)
        payouts[event, default: Distribution()].income += paid
        payouts[event, default: Distribution()].basis += basis
    }

    func result(assetID: String, currency: String) -> RealizedResult {
        let saleRate: Decimal? = soldCost > 0 ? saleProfit / soldCost : nil
        var dividendRate: Decimal?
        var paidProfit = saleProfit
        var returnBasis = soldCost
        for key in payouts.keys.sorted() {
            guard let event = payouts[key], event.basis > 0 else { continue }
            dividendRate = (dividendRate ?? 0) + event.income / event.basis
            paidProfit += event.income
            returnBasis += event.basis
        }
        let rate = saleRate.map { $0 + (dividendRate ?? 0) } ?? dividendRate
        return RealizedResult(currency: currency, profit: profit, rate: rate, missingCostCount: missingCostCount,
                              assetID: assetID, saleRate: saleRate, dividendRate: dividendRate,
                              zeroOpeningCount: zeroOpeningCount, mixedCount: mixedCount, paidProfit: paidProfit,
                              returnBasis: returnBasis)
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
    let realizedWeightUnavailable: Bool
    let realizedLines: [RealizedLine]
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
        let catalog = Dictionary(uniqueKeysWithValues: snapshot.assets.map { ($0.id, $0) })
        realizedLines = results.compactMap { result -> RealizedLine? in
            guard let id = result.assetID, let asset = catalog[id] else { return nil }
            return RealizedLine(asset: asset, result: result)
        }.sorted { lhs, rhs in
            let left = lhs.result.hasSplit ? 0 : 1
            let right = rhs.result.hasSplit ? 0 : 1
            return (left, lhs.asset.symbol, lhs.id) < (right, rhs.asset.symbol, rhs.id)
        }
        let eligible = results.filter { $0.rate != nil }
        // A common FX factor cancels. Only mixed currencies require conversion
        // for the return, including when all positions have been closed.
        let needsFX = Set(eligible.map(\.currency)).count > 1
        var converted: Decimal = 0, weightedSum: Decimal = 0, weight: Decimal = 0
        var missing = Set<String>()
        var valued = 0, skipped = 0
        var incomplete = false
        for result in results {
            let fx = result.currency == "CNY" ? 1 : snapshot.ratesToCNY?[result.currency]
            if let fx, fx.isFinite, fx > 0 {
                converted += result.profit * fx
                valued += 1
            } else {
                missing.insert(result.currency)
            }
            skipped += result.missingCostCount
            guard let rate = result.rate else { continue }
            guard let basis = result.returnBasis, basis > 0,
                  let multiplier = needsFX ? fx : 1, multiplier.isFinite, multiplier > 0 else {
                incomplete = true
                continue
            }
            let costWeight = basis * multiplier
            weightedSum += rate * costWeight
            weight += costWeight
        }
        realizedCNY = snapshot.realizedResults == nil || (!results.isEmpty && valued == 0) ? nil : converted
        // Only display a total when both sides are complete. A fully closed
        // portfolio has no unrealized profit and can still have realized gains.
        totalProfitCNY = pricedCount == snapshot.holdings.count && missing.isEmpty
            && (pricedCount > 0 || !results.isEmpty) ? realizedCNY.map { $0 + gain } : nil
        realizedWeightUnavailable = incomplete
        realizedReturn = !incomplete && weight > 0 ? NSDecimalNumber(decimal: weightedSum / weight).doubleValue : nil
        realizedAssetCount = eligible.count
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

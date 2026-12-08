import Foundation

struct LedgerData {
    struct Account: Decodable, Identifiable {
        let id, name: String
        var currency: String? = nil
    }
    struct Asset: Decodable, Identifiable {
        let id, symbol, name, assetType, currency: String
        var market: MarketAsset { .init(id: id, symbol: symbol, assetType: assetType, currency: currency) }
    }
    struct Trade: Decodable, Identifiable {
        let id: String
        let accountId, assetId: String?
        let tradeType: String
        let tradeTime: Date
        let price, quantity: Decimal
        // Local edits keep this tie-breaker when moving a row to another instant.
        var createdAt: Date? = nil

        static func precedes(_ lhs: Trade, _ rhs: Trade) -> Bool {
            if lhs.tradeTime != rhs.tradeTime { return lhs.tradeTime < rhs.tradeTime }
            guard let left = lhs.createdAt, let right = rhs.createdAt else {
                // Demo rows have no creation timestamps. Stable sort keeps their order.
                return lhs.createdAt != nil && rhs.createdAt == nil
            }
            return left == right ? lhs.id < rhs.id : left < right
        }
    }
    struct Manual: Decodable, Identifiable {
        let id: String
        let assetId: String?
        let price: Decimal
        let recordedAt: Date
    }
    struct Quote: Decodable, Identifiable {
        let assetId, source: String
        let currentPrice: Decimal?
        let quoteStatus: String
        let quoteAsOf: String?
        let quoteFetchedAt: Date?
        let history: [String: Decimal]
        let historyStatus: String
        var id: String { assetId }
    }
    struct Rate: Decodable, Identifiable {
        let pair, targetCurrency, baseCurrency: String
        let rate: Decimal?
        let status: String
        let asOf: String?
        var id: String { pair }
    }

    var accounts: [Account]
    var assets: [Asset]
    var trades: [Trade]
    let manual: [Manual]
    let quotes: [Quote]
    let rates: [Rate]

    /// One account and asset. The remaining free units are quantity - paidQuantity.
    /// All carrying cost belongs to paid units, including their share distributions.
    struct Lot {
        var quantity: Decimal = 0
        var paidQuantity: Decimal = 0
        var cost: Decimal = 0

        /// Allocate before rounding. An internal allocation can be smaller
        /// than the minimum quantity allowed on an entered trade.
        func paidPart(of amount: Decimal) -> Decimal {
            guard quantity > 0, paidQuantity > 0 else { return 0 }
            if paidQuantity == quantity { return amount }
            return amount * paidQuantity / quantity
        }
    }

    func snapshot(at now: Date) -> PortfolioSnapshot {
        let names = Dictionary(uniqueKeysWithValues: accounts.map { ($0.id, $0.name) })
        let instruments = Dictionary(uniqueKeysWithValues: assets.map { ($0.id, $0) })
        let market = Dictionary(uniqueKeysWithValues: quotes.map { ($0.id, $0) })
        var manualPrices: [String: Manual] = [:]
        var exchange: [String: Decimal] = ["CNY": 1]
        var issues: [LedgerWarning] = []
        var staleCurrencies = Set<String>()
        for row in rates where row.baseCurrency == "CNY" && row.targetCurrency != "CNY" {
            guard let rate = row.rate, rate > 0 else { continue }
            exchange[row.targetCurrency] = rate
            let date = LedgerDates.parse(row.asOf) ?? .distantPast
            if row.status != "ok" || now.timeIntervalSince(date) > 5 * 86400 {
                staleCurrencies.insert(row.targetCurrency)
            }
        }

        var history = LedgerTimeline()
        let usedIDs = Set(trades.compactMap(\.assetId))
        for row in quotes where usedIDs.contains(row.assetId) {
            guard let item = instruments[row.assetId], item.assetType != "Custom" else { continue }
            var lastCachedDay: String?
            for (day, close) in row.history where close >= 0 {
                history.close[day, default: [:]][row.assetId] = close
                if row.historyStatus != "ok", day > (lastCachedDay ?? "") { lastCachedDay = day }
            }
            if let latest = lastCachedDay {
                issues.append(.init(kind: .cachedHistory, assetID: row.assetId,
                                    detail: "缓存中最新的行情日期为 \(latest)"))
            }
            if let price = row.currentPrice, price >= 0, let date = LedgerDates.parse(row.quoteAsOf),
               MarketQuote(price: price, date: date, source: row.source).canSampleDay(for: item.market) {
                // Date-only values already describe a trading day. A full
                // timestamp needs to be interpreted in the exchange time zone.
                let key = row.quoteAsOf?.count == 10 ? date.formatted(LedgerDates.day)
                    : HistoryDay.key(date, asset: item.market)
                if history.close[key]?[row.assetId] == nil {
                    history.close[key, default: [:]][row.assetId] = price
                }
            }
        }
        for row in manual where row.recordedAt <= now && row.price >= 0 {
            guard let id = row.assetId, instruments[id]?.assetType == "Custom" else { continue }
            manualPrices[id] = row
            history.close[ManualPriceDay.key(row.recordedAt), default: [:]][id] = row.price
        }

        var lots: [String: Lot] = [:]
        var realized: [String: RealizedAsset] = [:]
        var records: [LedgerEntry] = []
        var scheduled: [LedgerEntry] = []
        var counts: [String: Int] = [:]
        var holdings: [Holding] = []
        var keys: [String: (String, String, Asset)] = [:]
        // The database provides a stable order for ties (trade_time, created_at, id).
        for trade in trades {
            // Every reference counts for account deletion, even a future or malformed trade.
            if let id = trade.accountId { counts[id, default: 0] += 1 }
            guard let accountID = trade.accountId, let assetID = trade.assetId,
                  let asset = instruments[assetID], let name = names[accountID] else {
                let missing = [trade.accountId.flatMap { names[$0] } == nil ? "账户" : nil,
                               trade.assetId.flatMap { instruments[$0] } == nil ? "资产" : nil].compactMap { $0 }
                issues.append(.init(kind: .missingLink, assetID: trade.assetId, accountID: trade.accountId,
                                    detail: "\(LedgerWarning.tradeTime(trade.tradeTime)) · 缺少\(missing.joined(separator: "和")) · 交易编号 \(trade.id)"))
                continue
            }
            let key = accountID + "/" + assetID
            let entry = LedgerEntry(id: trade.id, accountID: accountID, assetID: assetID,
                                    date: trade.tradeTime, account: name, symbol: asset.symbol,
                                    name: asset.name, tradeType: trade.tradeType, currency: asset.currency,
                                    quantity: trade.quantity, price: trade.price)
            if trade.tradeTime > now {
                scheduled.append(entry)
                continue
            }
            records.append(entry)
            var lot = lots[key] ?? Lot()
            let day = HistoryDay.key(trade.tradeTime, asset: asset.market)
            history.firstTrade = min(day, history.firstTrade ?? day)
            if trade.tradeType == TradeKind.dividend.rawValue {
                if trade.quantity.isFinite, trade.quantity > 0, trade.price.isFinite, trade.price > 0 {
                    // The eligible paid units carry this fraction of the entire
                    // cost. Only the payout, not this basis, needs a further split.
                    let basis = lot.quantity > 0 ? lot.cost * trade.quantity / lot.quantity : 0
                    realized[assetID, default: RealizedAsset()].dividend(
                        trade.price * trade.quantity, basis: basis, day: day, accountID: accountID,
                        lot: lot)
                } else {
                    issues.append(.init(kind: .invalidTrade, assetID: assetID, accountID: accountID,
                                        detail: "\(LedgerWarning.tradeTime(trade.tradeTime)) · 现金分红份额或单价无效"))
                }
                continue
            }
            guard let kind = TradeKind(rawValue: trade.tradeType),
                  kind.validPositionEntry(price: trade.price, quantity: trade.quantity) else {
                issues.append(.init(kind: .invalidTrade, assetID: assetID, accountID: accountID,
                                    detail: "\(LedgerWarning.tradeTime(trade.tradeTime)) · \(trade.tradeType) · 数量 \(trade.quantity) · 单价 \(trade.price)"))
                continue
            }
            let delta: Decimal
            let flowQuantity: Decimal
            if kind.addsShares {
                if kind == .reinvest {
                    // The reinvestment quantity is new shares, not the dividend
                    // entitlement. Measure the payout against the pre-buy position.
                    realized[assetID, default: RealizedAsset()].dividend(
                        trade.quantity * trade.price, basis: lot.cost, day: day, accountID: accountID,
                        lot: lot)
                }
                delta = trade.quantity
                if kind == .shareDividend {
                    // Without prior holdings there is no paid basis to inherit.
                    lot.paidQuantity += lot.paidPart(of: delta)
                } else if trade.price > 0 {
                    // The entire reinvestment buys paid units, even if the
                    // dividend was received on a mix of paid and gifted shares.
                    lot.paidQuantity += delta
                }
                // Both distributions are internal returns. Only an ordinary
                // purchase adds external funds. Free shares carry zero price.
                flowQuantity = kind == .buy ? delta : 0
                lot.cost += delta * trade.price
            } else {
                let remaining = SharePrecision(assetType: asset.assetType)
                    .normalized(lot.quantity - trade.quantity, beforeSale: lot.quantity)
                if remaining < 0 {
                    issues.append(.init(kind: .oversold, assetID: assetID, accountID: accountID,
                                        detail: "\(LedgerWarning.tradeTime(trade.tradeTime)) · 卖出 \(trade.quantity) 份 · 可用 \(lot.quantity) 份 · 超出 \(-remaining) 份"))
                }
                guard lot.quantity > 0 else { continue }
                delta = max(0, remaining) - lot.quantity
                flowQuantity = remaining < 0 ? -lot.quantity : -trade.quantity
                let retainedCost = remaining <= 0 ? 0 : lot.cost * remaining / lot.quantity
                realized[assetID, default: RealizedAsset()].sale(
                    proceeds: -flowQuantity * trade.price, cost: lot.cost - retainedCost,
                    lot: lot)
                lot.paidQuantity = lot.paidPart(of: max(0, remaining))
                lot.cost = retainedCost
            }
            lot.quantity += delta
            lots[key] = lot.quantity > 0 ? lot : nil
            keys[key] = (accountID, name, asset)
            history.changes[day, default: []].append(.init(id: assetID, position: key, quantity: lot.quantity,
                                                          cost: lot.cost, cashFlow: flowQuantity * trade.price))
            history.fx[assetID] = exchange[asset.currency.uppercased()]
        }

        for (key, lot) in lots where lot.quantity > 0 {
            guard let (accountID, account, asset) = keys[key] else { continue }
            let currency = asset.currency.uppercased()
            let quote = market[asset.id]
            let manualPrice = manualPrices[asset.id]
            let custom = asset.assetType == "Custom"
            let date = custom ? manualPrice?.recordedAt : LedgerDates.parse(quote?.quoteAsOf)
            let price = custom ? manualPrice?.price : quote?.currentPrice.flatMap { $0 >= 0 ? $0 : nil }
            let stale: Bool
            if custom {
                stale = price == nil
            } else if let price, let date, let quote, quote.quoteStatus == "ok" {
                let tick = MarketQuote(price: price, date: date, source: quote.source)
                if MarketQuotes.isIntradaySource(quote.source) || MarketQuotes.isNAV(tick) {
                    stale = !MarketQuotes.isFresh(tick, now: now)
                } else {
                    stale = date > now || now.timeIntervalSince(quote.quoteFetchedAt ?? .distantPast) > 900 ||
                        now.timeIntervalSince(date) > 5 * 86400
                }
            } else {
                stale = true
            }
            if exchange[currency] == nil {
                issues.append(.init(kind: .missingRate, assetID: asset.id, accountID: accountID,
                                    detail: "缺少 \(currency)/CNY 汇率"))
            }
            if staleCurrencies.contains(currency) {
                issues.append(.init(kind: .staleRate, assetID: asset.id, accountID: accountID,
                                    detail: "\(currency)/CNY 参考汇率可能已过期"))
            }
            if price == nil {
                issues.append(.init(kind: .missingPrice, assetID: asset.id, accountID: accountID,
                                    detail: custom ? "尚无可用的手工价格" : "未取得 \(currency) 报价"))
            }
            holdings.append(Holding(id: key, assetID: asset.id, account: account, symbol: asset.symbol,
                                    name: asset.name, assetType: asset.assetType, currency: currency,
                                    quantity: lot.quantity, averageCost: lot.cost / lot.quantity,
                                    price: price, fxToCNY: exchange[currency], quoteDate: date,
                                    source: custom ? "manual" : quote?.source, stale: stale, accountID: accountID,
                                    quoteDay: !custom && quote?.quoteAsOf?.count == 10 ? quote?.quoteAsOf : nil))
        }
        var gaps = ValuationGaps()
        let points = history.series(through: now, gaps: &gaps)
        issues += gaps.warnings(for: instruments)
        holdings.sort {
            let left = $0.valueCNY ?? -1, right = $1.valueCNY ?? -1
            return left == right ? $0.id < $1.id : left > right
        }
        let accountList = accounts.map {
            LedgerAccount(id: $0.id, name: $0.name, currency: $0.currency ?? "",
                          transactionCount: counts[$0.id, default: 0])
        }.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        let assetList = assets.map {
            LedgerAsset(id: $0.id, symbol: $0.symbol, name: $0.name, assetType: $0.assetType, currency: $0.currency)
        }.sorted { $0.symbol.localizedStandardCompare($1.symbol) == .orderedAscending }
        return PortfolioSnapshot(asOf: now, holdings: holdings, records: records.reversed(),
                                 performance: points.actual, warnings: LedgerWarning.summaries(issues),
                                 accounts: accountList, assets: assetList, scheduledRecords: scheduled,
                                 warningDetails: issues, realizedResults: assetList.compactMap {
                                     realized[$0.id]?.result(assetID: $0.id, currency: $0.currency.uppercased())
                                 }, ratesToCNY: exchange, estimatedPerformance: points.withEstimates,
                                 historyStart: history.firstTrade.flatMap(HistoryDay.day), historyEnd: points.lastDay)
    }
}

private struct LedgerTimeline {
    struct Change {
        let id, position: String
        // Post-trade balance and remaining cost from the original account-specific replay.
        let quantity, cost, cashFlow: Decimal
    }
    var firstTrade: String?
    var close: [String: [String: Decimal]] = [:]
    var changes: [String: [Change]] = [:]
    var fx: [String: Decimal] = [:]

    private struct Curve {
        var points: [ChartPoint] = []
        var previous: Decimal? = 0
        var index = 1.0
        var segment = 0

        mutating func append(_ date: Date, value: Decimal?, buys: Decimal, sales: Decimal, estimated: Bool) {
            guard let value else {
                // Keep earlier valuations but never compound across an unknown day.
                if previous != nil && !points.isEmpty { segment += 1 }
                previous = nil
                index = 1
                return
            }
            if let previous, previous + buys > 0 {
                let factor = (value + sales) / (previous + buys)
                index *= NSDecimalNumber(decimal: factor).doubleValue
            }
            points.append(ChartPoint(date: date, valueCNY: value, returnPct: (index - 1) * 100,
                                     segment: segment, estimated: estimated))
            previous = value
        }
    }

    func series(through now: Date, gaps: inout ValuationGaps)
        -> (actual: [ChartPoint], withEstimates: [ChartPoint]?, lastDay: Date?) {
        guard let start = firstTrade else { return ([], nil, nil) }
        let end = ManualPriceDay.key(now)
        var held: [String: Change] = [:], prices: [String: Decimal] = [:]
        var actual = Curve(), withEstimates: Curve?
        var lastDay: Date?
        for day in Set(close.keys).union(changes.keys).sorted() where day <= end {
            guard let date = HistoryDay.day(day) else { continue }
            let daily = close[day]
            let firstPrice = daily?.keys.contains { prices[$0] == nil } ?? false
            if let daily { prices.merge(daily) { _, new in new } }
            guard day >= start, !held.isEmpty || changes[day] != nil else { continue }
            // A long flat period has zero market value right up to the next buy.
            // Avoid drawing a gradual increase between a full sale and re-entry.
            if let lastDay, changes[day] != nil || firstPrice, date.timeIntervalSince(lastDay) > 86_400 {
                let priorDay = date.addingTimeInterval(-86_400)
                if held.isEmpty {
                    actual.append(priorDay, value: 0, buys: 0, sales: 0, estimated: false)
                    withEstimates?.append(priorDay, value: 0, buys: 0, sales: 0, estimated: false)
                } else if let prior = withEstimates?.points.last, prior.date == lastDay, prior.estimated {
                    // With no intervening price or trade the cost estimate
                    // stays flat until the next transaction or first price.
                    withEstimates?.append(priorDay, value: prior.valueCNY, buys: 0, sales: 0, estimated: true)
                }
            }
            lastDay = date
            var buys: Decimal = 0, sales: Decimal = 0, value: Decimal = 0
            var possible = true, usedCost = false
            for trade in changes[day] ?? [] {
                held[trade.position] = trade.quantity > 0 ? trade : nil
                guard let rate = fx[trade.id] else {
                    gaps.record(trade.id, day: day, missingRate: true)
                    possible = false
                    continue
                }
                let flow = trade.cashFlow * rate
                if flow > 0 { buys += flow } else { sales -= flow }
            }
            for position in held.values {
                let id = position.id
                guard let rate = fx[id] else {
                    gaps.record(id, day: day, missingPrice: prices[id] == nil, missingRate: true)
                    possible = false
                    continue
                }
                if let price = prices[id] {
                    value += position.quantity * price * rate
                } else {
                    gaps.record(id, day: day, missingPrice: true)
                    guard position.cost > 0 else { possible = false; continue }
                    value += position.cost * rate
                    usedCost = true
                }
            }
            // Clone only on the first fillable gap. Subsequent daily returns
            // depend on the preceding value, so the two paths compound separately.
            if possible && usedCost && withEstimates == nil { withEstimates = actual }
            actual.append(date, value: possible && !usedCost ? value : nil, buys: buys, sales: sales, estimated: false)
            withEstimates?.append(date, value: possible ? value : nil, buys: buys, sales: sales, estimated: usedCost)
        }
        return (actual.points, withEstimates?.points, lastDay)
    }
}

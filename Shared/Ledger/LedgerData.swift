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

    private struct Lot {
        var quantity: Decimal = 0
        var cost: Decimal = 0
    }

    func snapshot(at now: Date) -> PortfolioSnapshot {
        let names = Dictionary(uniqueKeysWithValues: accounts.map { ($0.id, $0.name) })
        let instruments = Dictionary(uniqueKeysWithValues: assets.map { ($0.id, $0) })
        let market = Dictionary(uniqueKeysWithValues: quotes.map { ($0.id, $0) })
        var manualPrices: [String: Manual] = [:]
        var exchange: [String: Decimal] = ["CNY": 1]
        var warnings = Set<String>()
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
        for row in quotes where usedIDs.contains(row.assetId) && instruments[row.assetId]?.assetType != "Custom" {
            for (day, close) in row.history where close >= 0 {
                history.close[day, default: [:]][row.assetId] = close
            }
            if row.historyStatus != "ok" && !row.history.isEmpty {
                warnings.insert("部分历史行情沿用上次成功的数据。")
            }
            if let price = row.currentPrice, price >= 0, let date = LedgerDates.parse(row.quoteAsOf),
               let item = instruments[row.assetId] {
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
        var records: [LedgerEntry] = []
        var scheduled: [LedgerEntry] = []
        var counts: [String: Int] = [:]
        var holdings: [Holding] = []
        var keys: [String: (String, String, Asset)] = [:]
        // The database provides a stable order for ties (trade_time, created_at, id).
        for trade in trades {
            // Every reference counts for deletion, even a future or malformed trade.
            if let id = trade.accountId { counts[id, default: 0] += 1 }
            guard let accountID = trade.accountId, let assetID = trade.assetId,
                  let asset = instruments[assetID], let name = names[accountID] else {
                warnings.insert("有流水缺少账户或资产关联，已跳过。")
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
            if trade.tradeType == "DIVIDEND" { continue }
            guard trade.price >= 0, trade.quantity > 0, ["BUY", "SELL"].contains(trade.tradeType) else {
                warnings.insert("有流水的方向、数量或价格异常，未纳入估值。")
                continue
            }
            var lot = lots[key] ?? Lot()
            let delta: Decimal
            let flowQuantity: Decimal
            if trade.tradeType == "BUY" {
                delta = trade.quantity
                flowQuantity = delta
                lot.cost += delta * trade.price
            } else {
                let remaining = SharePrecision(assetType: asset.assetType)
                    .normalized(lot.quantity - trade.quantity, beforeSale: lot.quantity)
                if remaining < 0 {
                    warnings.insert("发现超出持仓的卖出，按当时可用份额计算。")
                }
                guard lot.quantity > 0 else { continue }
                delta = max(0, remaining) - lot.quantity
                flowQuantity = remaining < 0 ? -lot.quantity : -trade.quantity
                lot.cost = remaining <= 0 ? 0 : lot.cost * remaining / lot.quantity
            }
            lot.quantity += delta
            lots[key] = lot
            keys[key] = (accountID, name, asset)
            let day = HistoryDay.key(trade.tradeTime, asset: asset.market)
            history.changes[day, default: []].append(.init(id: assetID, quantity: delta,
                                                          cashFlow: flowQuantity * trade.price))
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
            let stale = price == nil || (!custom && (quote?.quoteStatus != "ok" ||
                now.timeIntervalSince(quote?.quoteFetchedAt ?? .distantPast) > 900 ||
                now.timeIntervalSince(date ?? .distantPast) > 5 * 86400))
            if exchange[currency] == nil { warnings.insert("缺少 \(currency)/CNY 汇率，相关仓位未计入总额。") }
            if staleCurrencies.contains(currency) { warnings.insert("\(currency)/CNY 使用较早的参考汇率。") }
            if price == nil { warnings.insert("部分仓位缺少报价，未计入总额。") }
            holdings.append(Holding(id: key, assetID: asset.id, account: account, symbol: asset.symbol,
                                    name: asset.name, assetType: asset.assetType, currency: currency,
                                    quantity: lot.quantity, averageCost: lot.cost / lot.quantity,
                                    price: price, fxToCNY: exchange[currency], quoteDate: date,
                                    source: custom ? "manual" : quote?.source, stale: stale, accountID: accountID,
                                    quoteDay: !custom && quote?.quoteAsOf?.count == 10 ? quote?.quoteAsOf : nil))
        }
        let points = history.series(through: now, warnings: &warnings)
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
                                 performance: points, warnings: warnings.sorted(),
                                 accounts: accountList, assets: assetList, scheduledRecords: scheduled)
    }
}

private struct LedgerTimeline {
    struct Change {
        let id: String
        let quantity, cashFlow: Decimal
    }
    var close: [String: [String: Decimal]] = [:]
    var changes: [String: [Change]] = [:]
    var fx: [String: Decimal] = [:]

    func series(through now: Date, warnings: inout Set<String>) -> [ChartPoint] {
        guard let start = changes.keys.min() else { return [] }
        let end = ManualPriceDay.key(now)
        var units: [String: Decimal] = [:], prices: [String: Decimal] = [:]
        var result: [ChartPoint] = []
        var previous: Decimal? = 0
        var index = 1.0
        for day in Set(close.keys).union(changes.keys).sorted() where day <= end {
            guard let date = try? LedgerDates.day.parse(day) else { continue }
            if let daily = close[day] { prices.merge(daily) { _, new in new } }
            if day < start { continue }
            var buys: Decimal = 0, sales: Decimal = 0, value: Decimal = 0
            var complete = true
            for trade in changes[day] ?? [] {
                units[trade.id, default: 0] += trade.quantity
                if units[trade.id] == 0 { units[trade.id] = nil }
                guard let rate = fx[trade.id] else { complete = false; continue }
                let flow = trade.cashFlow * rate
                if flow > 0 { buys += flow } else { sales -= flow }
            }
            if units.isEmpty && changes[day] == nil { continue }
            for (id, quantity) in units {
                guard let price = prices[id], let rate = fx[id] else { complete = false; break }
                value += quantity * price * rate
            }
            guard complete else {
                // No stitched curve across missing valuations or exchange rates.
                result.removeAll(keepingCapacity: true)
                index = 1
                previous = nil
                warnings.insert("部分日期缺少完整估值，曲线仅展示最近连续可估值区间。")
                continue
            }
            if let previous, previous + buys > 0 {
                let factor = (value + sales) / (previous + buys)
                index *= NSDecimalNumber(decimal: factor).doubleValue
            }
            result.append(ChartPoint(date: date, valueCNY: value, returnPct: (index - 1) * 100))
            previous = value
        }
        return result
    }
}

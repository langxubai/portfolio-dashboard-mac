import Foundation

extension PortfolioLoader {
    static func demo() -> PortfolioSnapshot {
        demoLedger().snapshot(at: Date())
    }

    static func demoLedger() -> LedgerData {
        let now = Date()
        let account = LedgerData.Account(id: "paper", name: "模拟证券账户", currency: "USD")
        let fund = LedgerData.Account(id: "savings", name: "模拟基金账户", currency: "CNY")
        let examples: [(String, String, String, String, Decimal, Decimal, Decimal)] = [
            ("AAPL", "Apple", "Stock", "USD", 30, 184.2, 211.38),
            ("VOO", "标普 500 ETF", "ETF", "USD", 18, 468.45, 523.62),
            ("00700.HK", "腾讯控股", "Stock", "HKD", 100, 413, 386.8),
            ("510300.SS", "沪深 300 ETF", "ETF", "CNY", 8000, 3.64, 4.21),
            ("000001", "华夏成长混合", "FundCN", "CNY", 12000, 1.086, 1.019),
            ("ETH-USD", "以太坊", "Crypto", "USD", 0.5, 2442, 2885)
        ]
        var assets: [LedgerData.Asset] = []
        var trades: [LedgerData.Trade] = []
        var quotes: [LedgerData.Quote] = []
        for (i, example) in examples.enumerated() {
            let (symbol, name, type, currency, quantity, cost, price) = example
            let id = "sample-\(i)"
            let start = now.addingTimeInterval(-Double(365 - 35 * i) * 86400)
            assets.append(.init(id: id, symbol: symbol, name: name, assetType: type, currency: currency))
            trades.append(.init(id: id, accountId: currency == "CNY" ? fund.id : account.id, assetId: id,
                                tradeType: "BUY", tradeTime: start, price: cost, quantity: quantity))
            var history: [String: Decimal] = [:]
            for day in 0...(365 - 35 * i) {
                let time = start.addingTimeInterval(Double(day) * 86400)
                let progress = Double(day) / Double(365 - 35 * i)
                let phase = Double(day + i * 3)
                let noise = (sin(phase / 9) + sin(phase * 0.82) * 0.3 + sin(phase / 27) * 1.8) * 0.016
                let base = cost + (price - cost) * Decimal(progress)
                let market = MarketAsset(id: id, symbol: symbol, assetType: type, currency: currency)
                history[HistoryDay.key(time, asset: market)] = base * Decimal(1 + noise * sin(progress * .pi))
            }
            quotes.append(.init(assetId: id, source: "演示", currentPrice: price, quoteStatus: "ok",
                                quoteAsOf: now.ISO8601Format(), quoteFetchedAt: now,
                                history: history, historyStatus: "ok"))
        }
        let rates = [("USD", Decimal(7.13)), ("HKD", Decimal(0.91))].map {
            LedgerData.Rate(pair: $0.0 + "/CNY", targetCurrency: $0.0, baseCurrency: "CNY",
                            rate: $0.1, status: "ok", asOf: now.formatted(LedgerDates.day))
        }
        return LedgerData(accounts: [account, fund], assets: assets, trades: trades,
                          manual: [], quotes: quotes, rates: rates)
    }
}

import Foundation

extension MarketQuotes {
    static func supports(_ asset: MarketAsset, includeIntraday: Bool) -> Bool {
        instrument(asset, includeIntraday: includeIntraday) != nil
    }

    /// Old ledgers sometimes store a listed ETF as a six-digit FundCN code.
    /// Keep non-traded funds (including 519xxx) on published daily NAV. Exclude
    /// the Shanghai creation/redemption codes, which don't end in a zero.
    static func isMainlandETF(_ asset: MarketAsset) -> Bool {
        guard ["FundCN", "ETF", "Fund"].contains(asset.assetType), asset.currency.uppercased() == "CNY" else { return false }
        let code = asset.symbol.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        return code.range(of: #"^(159[0-9]{3}(\.SZ)?|(51[0-8][0-9]{2}|5[68][0-9]{3})0(\.S[SH])?)$"#,
                          options: .regularExpression) != nil
    }

    static func instrument(_ asset: MarketAsset, includeIntraday: Bool) -> Instrument? {
        guard includeIntraday else { return instrument(asset) }
        let symbol = asset.symbol.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        if isMainlandETF(asset) {
            return .tencent((symbol.hasPrefix("159") ? "sz" : "sh") + symbol.prefix(6))
        }
        if ["Stock", "ETF", "Fund"].contains(asset.assetType), asset.currency.uppercased() == "USD",
           symbol.range(of: #"^[A-Z]{1,7}[.-][A-Z]$"#, options: .regularExpression) != nil {
            return .tencent("us" + symbol.replacingOccurrences(of: "-", with: "."))
        }
        return instrument(asset)
    }

    static func isNAV(_ quote: MarketQuote) -> Bool { quote.source == "东方财富净值" }

    static func isIntradaySource(_ source: String) -> Bool {
        switch source {
        case "腾讯行情", "Coinbase", "Yahoo 最新成交", "Yahoo 分钟行情", "Yahoo 盘前分钟", "Yahoo 盘后分钟": return true
        default: return false
        }
    }

    /// Use only the market timestamp to order sources, never HTTP completion
    /// order. With equal timestamps prefer a reported tick to an OHLC sample.
    static func preferred(_ original: MarketQuote?, _ candidate: MarketQuote, now: Date) -> MarketQuote? {
        func valid(_ quote: MarketQuote) -> Bool {
            quote.price.isFinite && quote.price > 0 && quote.date <= now && quote.date.timeIntervalSince1970 > 0
        }
        let prior = original.flatMap { valid($0) ? $0 : nil }
        guard valid(candidate) else { return prior }
        guard let prior else { return candidate }
        if prior.date != candidate.date { return prior.date > candidate.date ? prior : candidate }
        func priority(_ source: String) -> Int {
            switch source {
            case "腾讯行情": return 2
            case "Yahoo 最新成交": return 1
            default: return isIntradaySource(source) ? 0 : -1
            }
        }
        return priority(candidate.source) > priority(prior.source) ? candidate : prior
    }

    /// Receives only validated market-prefixed Tencent codes, not raw user input.
    static func yahooSymbol(_ code: String) -> (symbol: String, currency: String)? {
        let suffix = String(code.dropFirst(2))
        switch code.prefix(2) {
        case "us": return (suffix.replacingOccurrences(of: ".", with: "-"), "USD")
        case "hk":
            guard let number = Int(suffix) else { return nil }
            return (String(format: "%04d.HK", number), "HKD")
        case "sh": return (suffix + ".SS", "CNY")
        case "sz": return (suffix + ".SZ", "CNY")
        default: return nil
        }
    }

    static func parseIntraday(_ data: Data, symbol: String, currency: String, now: Date = .now) -> MarketQuote? {
        struct Response: Decodable {
            struct Chart: Decodable { let result: [Series] }
            struct Series: Decodable {
                struct Meta: Decodable {
                    struct Periods: Decodable {
                        struct Window: Decodable { let start, end: Int64 }
                        let pre, post: Window?
                    }
                    let symbol, currency: String
                    let regularMarketPrice: Decimal?
                    let regularMarketTime: Int64?
                    let currentTradingPeriod: Periods?
                    let dataGranularity: String?
                }
                struct Indicators: Decodable {
                    struct Row: Decodable { let close: [Decimal?]? }
                    let quote: [Row]?
                }
                let meta: Meta
                let timestamp: [Int64]?
                let indicators: Indicators?
            }
            let chart: Chart
        }
        guard let reply = try? JSONDecoder().decode(Response.self, from: data),
              let series = reply.chart.result.first, series.meta.symbol.uppercased() == symbol,
              series.meta.currency.uppercased() == currency else { return nil }
        let meta = series.meta
        var best: MarketQuote?
        func consider(_ price: Decimal, _ timestamp: Int64, _ source: String) {
            let date = Date(timeIntervalSince1970: Double(timestamp))
            guard date <= now, date >= (best?.date ?? .distantPast) else { return }
            var raw = price, rounded = Decimal()
            NSDecimalRound(&rounded, &raw, 8, .plain)
            best = preferred(best, MarketQuote(price: rounded, date: date, source: source), now: now)
        }
        if let price = meta.regularMarketPrice, let stamp = meta.regularMarketTime {
            consider(price, stamp, "Yahoo 最新成交")
        }
        // Never use a previous close or pair a price with a different bar's time.
        guard meta.dataGranularity == "1m", let times = series.timestamp,
              let closes = series.indicators?.quote?.first?.close, closes.count == times.count else { return best }
        for i in times.indices.reversed() {
            guard let price = closes[i], price > 0 else { continue }
            let stamp = times[i]
            var source = "Yahoo 分钟行情"
            if let pre = meta.currentTradingPeriod?.pre, pre.start <= stamp, stamp < pre.end { source = "Yahoo 盘前分钟" }
            if let post = meta.currentTradingPeriod?.post, post.start <= stamp, stamp < post.end { source = "Yahoo 盘后分钟" }
            consider(price, stamp, source)
        }
        return best
    }
}

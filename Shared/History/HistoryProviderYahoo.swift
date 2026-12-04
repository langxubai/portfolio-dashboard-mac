import Foundation

extension HistoryProvider {
    /// Secondary public source for exchange-traded instruments only. Reject
    /// symbol or currency mismatches and align the bars to the exchange day.
    static func yahoo(_ asset: MarketAsset, _ start: Date, _ end: Date, _ load: Load) async throws -> HistoryDownload {
        struct Payload: Decodable {
            struct Chart: Decodable { let result: [Series] }
            struct Series: Decodable {
                struct Meta: Decodable { let symbol, currency, exchangeTimezoneName: String }
                struct Indicators: Decodable {
                    struct Quote: Decodable { let close: [Decimal?] }
                    let quote: [Quote]
                }
                let meta: Meta
                let timestamp: [Int64]
                let indicators: Indicators
            }
            let chart: Chart
        }
        let currency = asset.currency.uppercased()
        var ticker = asset.symbol.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        switch currency {
        case "USD": ticker = ticker.replacingOccurrences(of: ".", with: "-")
        case "HKD":
            guard let code = Int(ticker.dropLast(3)) else { throw Failure.unsupported }
            ticker = String(format: "%04d.HK", code)
        case "CNY": if ticker.hasSuffix(".SH") { ticker = String(ticker.dropLast(3)) + ".SS" }
        default: throw Failure.unsupported
        }
        let first = start.formatted(LedgerDates.day), last = end.formatted(LedgerDates.day)
        let lower = Int64(start.timeIntervalSince1970 - day)
        let upper = Int64(end.timeIntervalSince1970 + 2 * day)
        let url = "https://query1.finance.yahoo.com/v8/finance/chart/\(ticker)?period1=\(lower)&period2=\(upper)&interval=1d"
        let payload = try JSONDecoder().decode(Payload.self, from: await load(request(url)))
        guard let series = payload.chart.result.first, series.meta.symbol.uppercased() == ticker,
              series.meta.currency.uppercased() == currency,
              let zone = TimeZone(identifier: series.meta.exchangeTimezoneName),
              let closes = series.indicators.quote.first?.close, closes.count == series.timestamp.count
        else { throw Failure.inconsistent }
        let format = Date.ISO8601FormatStyle(timeZone: zone).year().month().day()
        var output = Prices()
        for (epoch, raw) in zip(series.timestamp, closes) {
            guard var raw else { continue }
            let key = Date(timeIntervalSince1970: Double(epoch)).formatted(format)
            guard first <= key, key <= last else { continue }
            var rounded = Decimal()
            NSDecimalRound(&rounded, &raw, 8, .plain)
            try store(rounded, for: key, in: &output)
        }
        return try result(output, "Yahoo 日线")
    }
}

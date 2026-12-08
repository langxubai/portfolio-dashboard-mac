import CoreFoundation
import Foundation

/// Only public instrument codes leave the Mac. Each response carries the provider's
/// market time, which can differ substantially from the time of the HTTP request.
enum MarketQuotes {
    private static let session: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.urlCache = nil
        config.httpShouldSetCookies = false
        config.httpCookieStorage = nil
        config.urlCredentialStorage = nil
        config.timeoutIntervalForRequest = 8
        config.timeoutIntervalForResource = 12
        config.httpMaximumConnectionsPerHost = 4
        return URLSession(configuration: config)
    }()

    static func supports(_ asset: MarketAsset) -> Bool { instrument(asset) != nil }

    static func isFresh(_ quote: MarketQuote, now: Date = Date()) -> Bool {
        guard quote.price.isFinite, quote.price > 0, quote.date <= now else { return false }
        let age = now.timeIntervalSince(quote.date)
        switch quote.source {
        case "Coinbase": return age <= 5 * 60
        case "东方财富净值":
            var calendar = Calendar(identifier: .gregorian)
            calendar.timeZone = TimeZone(identifier: "Asia/Shanghai")!
            return calendar.isDate(quote.date, inSameDayAs: now)
        default: return isIntradaySource(quote.source) && age <= 20 * 60
        }
    }

    enum Instrument: Hashable {
        case tencent(String), coinbase(String), nav(String)
    }

    static func instrument(_ asset: MarketAsset) -> Instrument? {
        let symbol = asset.symbol.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        let currency = asset.currency.uppercased()
        func matches(_ pattern: String) -> Bool {
            symbol.range(of: pattern, options: .regularExpression) != nil
        }
        switch asset.assetType {
        case "Stock", "ETF", "Fund":
            if currency == "USD", matches("^[A-Z]{1,8}$") { return .tencent("us" + symbol) }
            if currency == "HKD", matches(#"^[0-9]{1,5}\.HK$"#), let code = Int(symbol.dropLast(3)) {
                return .tencent(String(format: "hk%05d", code))
            }
            if currency == "CNY", matches(#"^[0-9]{6}\.(SS|SH|SZ)$"#) {
                return .tencent((symbol.hasSuffix(".SZ") ? "sz" : "sh") + symbol.prefix(6))
            }
        case "Crypto" where currency == "USD" && matches("^[A-Z0-9]{2,12}-USD$"):
            return .coinbase(symbol)
        case "FundCN" where currency == "CNY" && matches("^[0-9]{6}$"):
            return .nav(symbol)
        default: break
        }
        return nil
    }

    static func fetch(_ assets: [MarketAsset], includeIntraday: Bool = false) async -> [String: MarketQuote] {
        var ids: [Instrument: Set<String>] = [:]
        for asset in assets {
            if let key = instrument(asset, includeIntraday: includeIntraday) { ids[key, default: []].insert(asset.id) }
        }
        var stocks: [String] = []
        var requests: [Request] = []
        for instrument in ids.keys {
            switch instrument {
            case .tencent(let code): stocks.append(code)
            case .coinbase(let symbol): requests.append(.crypto(symbol))
            case .nav(let code): requests.append(.fund(code))
            }
        }
        for index in stride(from: 0, to: stocks.count, by: 50) {
            requests.insert(.stocks(Array(stocks[index...].prefix(50))), at: 0)
        }

        if includeIntraday {
            // Keep batch and NAV requests first. Ask for the US extended
            // session even when the primary source reports the regular close.
            let ordered = stocks.sorted { ($0.hasPrefix("us") ? 0 : 1, $0) < ($1.hasPrefix("us") ? 0 : 1, $1) }
            requests.append(contentsOf: ordered.map(Request.intraday))
        }
        guard !requests.isEmpty else { return [:] }
        // Use at most four HTTP tasks. A stalled secondary source must not
        // delay a manual refresh indefinitely or discard completed batches.
        var results: [String: MarketQuote] = [:]
        await withTaskGroup(of: [Instrument: MarketQuote]?.self) { group in
            var queue = requests.dropFirst(4).makeIterator()
            var remaining = requests.count
            if includeIntraday {
                group.addTask {
                    try? await Task.sleep(for: .seconds(14))
                    return nil
                }
            }
            for request in requests.prefix(4) {
                group.addTask { await run(request) }
            }
            for await batch in group {
                guard let batch, !Task.isCancelled else { break }
                let received = Date()
                for (key, quote) in batch {
                    for id in ids[key] ?? [] {
                        results[id] = includeIntraday ? preferred(results[id], quote, now: received) : quote
                    }
                }
                remaining -= 1
                if remaining == 0 { break }
                if let next = queue.next() {
                    group.addTask { await run(next) }
                }
            }
            group.cancelAll()
        }
        return results
    }

    private enum Request {
        case stocks([String]), crypto(String), fund(String), intraday(String)
    }

    private static func run(_ job: Request) async -> [Instrument: MarketQuote] {
        do {
            switch job {
            case .stocks(let codes):
                let data = try await download("https://qt.gtimg.cn/?q=" + codes.joined(separator: ","))
                let encoding = CFStringConvertEncodingToNSStringEncoding(
                    CFStringEncoding(CFStringEncodings.GB_18030_2000.rawValue)
                )
                guard let text = String(data: data, encoding: .init(rawValue: encoding)) else { return [:] }
                return parseStocks(text, requested: Set(codes))
            case .intraday(let code):
                guard let ticker = yahooSymbol(code) else { return [:] }
                let url = "https://query1.finance.yahoo.com/v8/finance/chart/\(ticker.symbol)?range=1d&interval=1m&includePrePost=true"
                let data = try await download(url)
                if let quote = parseIntraday(data, symbol: ticker.symbol, currency: ticker.currency) {
                    return [.tencent(code): quote]
                }
            case .crypto(let symbol):
                let data = try await download("https://api.exchange.coinbase.com/products/\(symbol)/ticker")
                if let quote = parseCrypto(data) { return [.coinbase(symbol): quote] }
            case .fund(let code):
                let data = try await download(
                    "https://api.fund.eastmoney.com/f10/lsjz?fundCode=\(code)&pageIndex=1&pageSize=1",
                    referer: "https://fundf10.eastmoney.com/"
                )
                if let quote = parseFund(data) { return [.nav(code): quote] }
            }
        } catch {
            // Retain other providers' successes, but never synthesize a quote.
        }
        return [:]
    }

    private static func download(_ address: String, referer: String? = nil) async throws -> Data {
        guard let url = URL(string: address) else { throw URLError(.badURL) }
        var request = URLRequest(url: url)
        if let referer { request.setValue(referer, forHTTPHeaderField: "Referer") }
        if url.host == "query1.finance.yahoo.com" {
            request.setValue("Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 Safari/605.1.15",
                             forHTTPHeaderField: "User-Agent")
            request.timeoutInterval = 5
        }
        let (data, response) = try await session.data(for: request, delegate: RedirectBlocker())
        guard let http = response as? HTTPURLResponse, http.statusCode == 200,
              http.url?.host == url.host, data.count < 2_000_000 else { throw URLError(.badServerResponse) }
        return data
    }

    private static func positive(_ value: String) -> Decimal? {
        guard value.range(of: #"^[0-9]+(\.[0-9]+)?$"#, options: .regularExpression) != nil,
              let price = Decimal(string: value, locale: Locale(identifier: "en_US_POSIX")),
              price > 0, price.isFinite else { return nil }
        return price
    }

    private static func marketDate(_ value: String, zone: String) -> Date? {
        let stamp = value.replacingOccurrences(of: "/", with: "-")
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: zone)
        formatter.dateFormat = stamp.count == 14 ? "yyyyMMddHHmmss" : "yyyy-MM-dd HH:mm:ss"
        formatter.isLenient = false
        return formatter.date(from: stamp)
    }

    static func parseStocks(_ text: String, requested: Set<String>) -> [Instrument: MarketQuote] {
        var quotes: [Instrument: MarketQuote] = [:]
        for row in text.components(separatedBy: ";") {
            let fields = row.trimmingCharacters(in: .whitespacesAndNewlines).components(separatedBy: "=\"")
            guard fields.count == 2, fields[0].hasPrefix("v_"), fields[1].hasSuffix("\"") else { continue }
            let code = String(fields[0].dropFirst(2))
            guard requested.contains(code) else { continue }
            let parts = fields[1].dropLast().components(separatedBy: "~")
            let isUS = code.hasPrefix("us")
            guard parts.count >= 36 else { continue }
            // Older regional payloads omit the currency field. Reject an
            // explicit counter-currency mismatch whenever it is supplied.
            if !isUS {
                let hk = code.hasPrefix("hk")
                let column = hk ? 75 : 82
                if parts.indices.contains(column), parts[column].count == 3,
                   parts[column].allSatisfy({ $0.isASCII && $0.isUppercase }),
                   parts[column] != (hk ? "HKD" : "CNY") { continue }
            }
            let expected = code.dropFirst(2)
            // A share class may contain a dot before the exchange suffix.
            let symbol = parts[2]
            let withoutMarket = symbol.lastIndex(of: ".").map { symbol[..<$0] }
            guard symbol == expected || (isUS && withoutMarket == expected),
                  !isUS || parts[35] == "USD", let price = positive(parts[3]),
                  let timestamp = marketDate(parts[30], zone: isUS ? "America/New_York" : "Asia/Shanghai")
            else { continue }
            quotes[.tencent(code)] = MarketQuote(price: price, date: timestamp, source: "腾讯行情")
        }
        return quotes
    }

    static func parseCrypto(_ data: Data) -> MarketQuote? {
        struct Ticker: Decodable { let price: String; let time: String }
        guard let record = try? JSONDecoder().decode(Ticker.self, from: data),
              let price = positive(record.price) else { return nil }
        let format = ISO8601DateFormatter()
        format.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        guard let date = format.date(from: record.time) ?? ISO8601DateFormatter().date(from: record.time) else {
            return nil
        }
        return MarketQuote(price: price, date: date, source: "Coinbase")
    }

    static func parseFund(_ data: Data) -> MarketQuote? {
        struct NAV: Decodable { let FSRQ: String; let DWJZ: String }
        struct Records: Decodable { let LSJZList: [NAV] }
        struct FundResponse: Decodable { let ErrCode: Int; let Data: Records }
        guard let record = try? JSONDecoder().decode(FundResponse.self, from: data), record.ErrCode == 0,
              let row = record.Data.LSJZList.first, let price = positive(row.DWJZ),
              let date = marketDate(row.FSRQ + " 15:00:00", zone: "Asia/Shanghai") else { return nil }
        return MarketQuote(price: price, date: date, source: "东方财富净值")
    }
}

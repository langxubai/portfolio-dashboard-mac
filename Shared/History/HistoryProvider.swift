import Foundation
import CoreFoundation

struct HistoryDownload {
    let prices: [String: Decimal]
    let source: String
}

enum HistoryProvider {
    typealias Prices = [String: Decimal]
    typealias Load = (URLRequest) async throws -> Data

    enum Failure: LocalizedError {
        case unsupported, dates, empty, inconsistent, unavailable
        var errorDescription: String? {
            switch self {
            case .unsupported: return "当前代码、类型或币种不支持自动历史行情。"
            case .dates: return "历史行情的起止日期不正确。"
            case .empty: return "所选区间暂未发布行情，可能休市或尚未上市。"
            case .inconsistent: return "历史行情返回不完整或与标的不符，请稍后重试。"
            case .unavailable: return "历史行情服务暂时不可用，请稍后重试。"
            }
        }
    }

    private static let session: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.urlCache = nil
        config.urlCredentialStorage = nil
        config.httpCookieStorage = nil
        config.timeoutIntervalForRequest = 8
        config.timeoutIntervalForResource = 14
        config.httpMaximumConnectionsPerHost = 4
        return URLSession(configuration: config)
    }()

    static func supports(_ asset: MarketAsset) -> Bool { instrument(asset) != nil }

    private static func instrument(_ asset: MarketAsset) -> MarketQuotes.Instrument? {
        guard asset.assetType != "Custom" else { return nil }
        // Tencent uses a period for US share classes. Yahoo uses a hyphen.
        let symbol = asset.symbol.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        if ["Stock", "ETF", "Fund"].contains(asset.assetType), asset.currency.uppercased() == "USD",
           symbol.range(of: #"^[A-Z]{1,7}[.-][A-Z]$"#, options: .regularExpression) != nil {
            return .tencent("us" + symbol.replacingOccurrences(of: "-", with: "."))
        }
        return MarketQuotes.instrument(asset)
    }

    static func fetch(_ asset: MarketAsset, from: String, through: String) async throws -> HistoryDownload {
        try await fetch(asset, from: from, through: through, load: download)
    }

    static func fetch(_ asset: MarketAsset, from: String, through: String, load: Load) async throws -> HistoryDownload {
        guard let key = instrument(asset) else { throw Failure.unsupported }
        guard let start = date(from), let end = date(through), start <= end, from >= "1900-01-01",
              through <= Date().formatted(LedgerDates.day) else { throw Failure.dates }
        try Task.checkCancellation()
        do {
            switch key {
            case .nav(let code):
                return try await fund(code, start, end, load)
            case .tencent(let code):
                do {
                    let prices = try await tencent(code, start, end, load)
                    return try result(prices, "腾讯日线")
                } catch {
                    try Task.checkCancellation()
                    // An empty weekend is normal. Do not query a second service
                    // for such short market closures.
                    if case Failure.empty = error, end.timeIntervalSince(start) < 7 * day { throw error }
                    let original = error
                    do { return try await yahoo(asset, start, end, load) }
                    catch { try Task.checkCancellation(); throw original }
                }
            case .coinbase(let symbol):
                do {
                    let prices = try await coinbase(symbol, start, end, load)
                    return try result(prices, "Coinbase 日线")
                } catch {
                    try Task.checkCancellation()
                    let original = error
                    do { return try await yahoo(asset, start, end, load) }
                    catch { try Task.checkCancellation(); throw original }
                }
            }
        } catch is CancellationError { throw CancellationError() }
        catch let failure as Failure { throw failure }
        catch {
            try Task.checkCancellation()
            if error is DecodingError { throw Failure.inconsistent }
            throw Failure.unavailable
        }
    }

    static let day: TimeInterval = 86_400
    static func date(_ text: String) -> Date? {
        guard text.utf8.count == 10, let date = LedgerDates.parse(text),
              date.formatted(LedgerDates.day) == text else { return nil }
        return date
    }

    static func result(_ prices: Prices, _ source: String) throws -> HistoryDownload {
        guard !prices.isEmpty else { throw Failure.empty }
        return HistoryDownload(prices: prices, source: source)
    }

    static func request(_ url: String, referer: String? = nil) throws -> URLRequest {
        try Task.checkCancellation()
        guard let url = URL(string: url) else { throw Failure.unsupported }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 8)
        request.setValue("Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 Version/18.0 Safari/605.1.15", forHTTPHeaderField: "User-Agent")
        if let referer { request.setValue(referer, forHTTPHeaderField: "Referer") }
        return request
    }

    private static func download(_ request: URLRequest) async throws -> Data {
        let (data, response) = try await session.data(for: request, delegate: RedirectBlocker())
        try Task.checkCancellation()
        guard let http = response as? HTTPURLResponse, http.statusCode == 200,
              !data.isEmpty, data.count <= 10_000_000 else { throw Failure.unavailable }
        return data
    }

    static func positive(_ text: String) throws -> Decimal {
        guard text.range(of: #"^\d+(?:\.\d+)?$"#, options: .regularExpression) != nil,
              let price = Decimal(string: text, locale: Locale(identifier: "en_US_POSIX")),
              price > 0, price.isFinite else { throw Failure.inconsistent }
        return price
    }

    static func store(_ price: Decimal, for key: String, in output: inout Prices) throws {
        guard price.isFinite, price > 0, output[key] == nil else { throw Failure.inconsistent }
        output[key] = price
    }

    private static func tencent(_ symbol: String, _ start: Date, _ end: Date, _ load: Load) async throws -> Prices {
        var code = symbol
        if symbol.hasPrefix("us") {
            let data = try await load(request("https://qt.gtimg.cn/?q=" + symbol))
            let raw = CFStringConvertEncodingToNSStringEncoding(CFStringEncoding(CFStringEncodings.GB_18030_2000.rawValue))
            guard let text = String(data: data, encoding: .init(rawValue: raw)),
                  text.hasPrefix("v_\(symbol)=\"") else { throw Failure.inconsistent }
            let fields = text.components(separatedBy: "~")
            let ticker = String(symbol.dropFirst(2))
            guard fields.count > 35, fields[35] == "USD",
                  [ticker + ".OQ", ticker + ".AM", ticker + ".N"].contains(fields[2])
            else { throw Failure.inconsistent }
            code = "us" + fields[2]
        }
        struct Response: Decodable { let code: Int; let data: [String: Series] }
        struct Series: Decodable { let day: [Candle] }
        // Additional Tencent fields include corporate actions of mixed types.
        struct Candle: Decodable {
            let date, close: String
            init(from decoder: Decoder) throws {
                var row = try decoder.unkeyedContainer()
                date = try row.decode(String.self)
                _ = try row.decode(String.self)
                close = try row.decode(String.self)
            }
        }
        var output = Prices()
        var cursor = start
        while cursor <= end {
            // Fewer calendar days than the API's 640-record cap, even if every
            // day had a quote. Empty pages are possible before listing.
            let stop = min(end, cursor.addingTimeInterval(365 * day))
            let first = cursor.formatted(LedgerDates.day), last = stop.formatted(LedgerDates.day)
            let url = "https://web.ifzq.gtimg.cn/appstock/app/fqkline/get?param=\(code),day,\(first),\(last),640,"
            let data = try await load(request(url, referer: "https://gu.qq.com/"))
            let payload = try JSONDecoder().decode(Response.self, from: data)
            guard payload.code == 0, let candles = payload.data[code]?.day else { throw Failure.inconsistent }
            for item in candles {
                guard date(item.date) != nil, item.date >= first, item.date <= last else { throw Failure.inconsistent }
                try store(positive(item.close), for: item.date, in: &output)
            }
            cursor = stop.addingTimeInterval(day)
        }
        return output
    }

    private static func coinbase(_ symbol: String, _ start: Date, _ end: Date, _ load: Load) async throws -> Prices {
        var output = Prices()
        var cursor = start
        while cursor <= end {
            // Coinbase limits candles to 300 and may include earlier buckets.
            let next = min(end.addingTimeInterval(day), cursor.addingTimeInterval(290 * day))
            let url = "https://api.exchange.coinbase.com/products/\(symbol)/candles?granularity=86400&start=\(cursor.formatted(.iso8601))&end=\(next.formatted(.iso8601))"
            let rows = try JSONDecoder().decode([[Decimal]].self, from: await load(request(url)))
            for row in rows {
                guard row.count >= 5 else { throw Failure.inconsistent }
                let stamp = NSDecimalNumber(decimal: row[0]).doubleValue
                guard stamp.isFinite, stamp.truncatingRemainder(dividingBy: day) == 0 else { throw Failure.inconsistent }
                let time = Date(timeIntervalSince1970: stamp)
                guard time >= cursor, time < next else { continue }
                try store(row[4], for: time.formatted(LedgerDates.day), in: &output)
            }
            cursor = next
        }
        return output
    }
}

import Foundation

enum LedgerIssue: LocalizedError {
    case invalidConfig, access, offline, unexpected, changed

    var errorDescription: String? {
        switch self {
        case .invalidConfig: return "请核对 Supabase 项目根地址和访问密钥，地址须使用 HTTPS。"
        case .access: return "数据源拒绝读取，请核对访问权限及行情快照表的授权。"
        case .offline: return "暂时无法连接账本，请检查网络并重试。"
        case .unexpected: return "账本返回格式不符，请检查数据表和行情快照字段。"
        case .changed: return "分页期间账本发生变化，请重新同步。"
        }
    }
}

enum LedgerDates {
    static let day = Date.ISO8601FormatStyle().year().month().day()

    static func parse(_ text: String?) -> Date? {
        guard let text else { return nil }
        if text.count == 10 { return try? day.parse(text) }
        return (try? Date.ISO8601FormatStyle(includingFractionalSeconds: true).parse(text))
            ?? (try? Date.ISO8601FormatStyle().parse(text))
    }
}

// Only GET requests to the selected project's REST endpoint. Never follow a
// redirect with the project-specific apikey header.
private final class RedirectBlocker: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

struct LedgerReader {
    let config: DatabaseConfig
    let session: URLSession

    init(config: DatabaseConfig, session: URLSession) throws {
        let url = config.baseURL
        guard url.scheme?.lowercased() == "https", let host = url.host, !host.isEmpty,
              url.user == nil, url.password == nil, url.query == nil, url.fragment == nil,
              ["", "/"].contains(url.path), !config.key.isEmpty,
              !config.key.contains(where: \.isWhitespace) else { throw LedgerIssue.invalidConfig }
        self.config = config
        self.session = session
    }

    func read<Row: Decodable & Identifiable>(_ table: String, fields: String,
                                             order: String = "id.asc") async throws -> [Row] where Row.ID == String {
        var rows: [Row] = []
        var seen = Set<String>()
        var total: Int?
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        decoder.dateDecodingStrategy = .custom { decoder in
            let string = try decoder.singleValueContainer().decode(String.self)
            guard let date = LedgerDates.parse(string) else { throw LedgerIssue.unexpected }
            return date
        }
        repeat {
            try Task.checkCancellation()
            let endpoint = config.baseURL.appending(path: "rest/v1").appending(component: table)
            let url = endpoint.appending(queryItems: [
                URLQueryItem(name: "select", value: fields),
                URLQueryItem(name: "order", value: order),
                URLQueryItem(name: "offset", value: String(rows.count)),
                URLQueryItem(name: "limit", value: "500")
            ])
            var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 20)
            request.setValue(config.key, forHTTPHeaderField: "apikey")
            if !config.key.hasPrefix("sb_") {
                request.setValue("Bearer \(config.key)", forHTTPHeaderField: "Authorization")
            }
            request.setValue("count=exact", forHTTPHeaderField: "Prefer")
            let data: Data
            let response: URLResponse
            do {
                (data, response) = try await session.data(for: request, delegate: RedirectBlocker())
            } catch {
                try Task.checkCancellation()
                throw LedgerIssue.offline
            }
            guard let http = response as? HTTPURLResponse else { throw LedgerIssue.unexpected }
            if [401, 403].contains(http.statusCode) { throw LedgerIssue.access }
            if http.statusCode >= 500 || http.statusCode == 429 { throw LedgerIssue.offline }
            guard (200..<300).contains(http.statusCode),
                  let page = try? decoder.decode([Row].self, from: data) else { throw LedgerIssue.unexpected }
            if let suffix = http.value(forHTTPHeaderField: "Content-Range")?.split(separator: "/").last,
               let count = Int(suffix) {
                if let total, total != count { throw LedgerIssue.changed }
                total = count
            }
            guard page.allSatisfy({ seen.insert($0.id).inserted }) else { throw LedgerIssue.changed }
            rows.append(contentsOf: page)
            if let total {
                if rows.count == total { break }
                if page.isEmpty || rows.count > total { throw LedgerIssue.changed }
            } else if page.isEmpty { break }
        } while true
        return rows
    }
}

enum PortfolioLoader {
    static func load(_ config: DatabaseConfig) async throws -> PortfolioSnapshot {
        let settings = URLSessionConfiguration.ephemeral
        settings.urlCache = nil
        settings.httpCookieStorage = nil
        settings.urlCredentialStorage = nil
        settings.timeoutIntervalForResource = 45
        let session = URLSession(configuration: settings)
        defer { session.invalidateAndCancel() }
        let reader = try LedgerReader(config: config, session: session)
        async let accounts: [LedgerData.Account] = reader.read("accounts", fields: "id,name")
        async let assets: [LedgerData.Asset] = reader.read("assets", fields: "id,symbol,name,asset_type,currency")
        async let trades: [LedgerData.Trade] = reader.read(
            "transactions", fields: "id,account_id,asset_id,trade_type,trade_time,price,quantity",
            order: "trade_time.asc,created_at.asc,id.asc")
        async let custom: [LedgerData.Manual] = reader.read(
            "custom_asset_prices", fields: "id,asset_id,price,recorded_at", order: "recorded_at.asc,id.asc")
        async let quotes: [LedgerData.Quote] = reader.read(
            "market_asset_snapshots",
            fields: "asset_id,source,current_price,quote_status,quote_as_of,quote_fetched_at,history,history_status",
            order: "asset_id.asc")
        async let fx: [LedgerData.Rate] = reader.read(
            "market_fx_snapshots", fields: "pair,target_currency,base_currency,rate,status,as_of", order: "pair.asc")
        let ledger = try await LedgerData(accounts: accounts, assets: assets, trades: trades,
                                          manual: custom, quotes: quotes, rates: fx)
        try Task.checkCancellation()
        return ledger.snapshot(at: Date())
    }
}

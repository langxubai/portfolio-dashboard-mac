import Foundation

/// Two independent symbol directories. Only parse data, never execute the
/// JavaScript assignment returned by the Tencent suggestion service.
enum QuoteSearch {
    static func crypto(_ base: String, session: URLSession) async throws -> [AssetMatch] {
        guard base.matchesCode(#"^[A-Z0-9]{2,12}$"#) else { return [] }
        let root = "https://api.exchange.coinbase.com"
        async let product = load(root + "/products/" + base + "-USD", parameters: [:], session: session)
        async let listing = load(root + "/currencies/" + base, parameters: [:], session: session)
        return try await decodeCoinbase(product: product, listing: listing, base: base)
    }

    static func decodeCoinbase(product: Data, listing: Data, base: String) throws -> [AssetMatch] {
        struct Product: Decodable { let id, base_currency, quote_currency, status: String }
        struct Listing: Decodable {
            struct Details: Decodable { let type: String }
            let id, name: String
            let details: Details
        }
        let pair = try JSONDecoder().decode(Product.self, from: product)
        let coin = try JSONDecoder().decode(Listing.self, from: listing)
        guard pair.id == base + "-USD", pair.base_currency == base, pair.quote_currency == "USD",
              pair.status == "online", coin.id == base, coin.details.type == "crypto" else { return [] }
        return [.init(symbol: pair.id, name: coin.name, assetType: "Crypto", currency: "USD",
                      market: "现货", source: "Coinbase")]
    }

    static func yahoo(_ term: String, session: URLSession) async throws -> [AssetMatch] {
        let params = ["q": term, "quotesCount": "18", "newsCount": "0", "listsCount": "0"]
        return try decodeYahoo(await load("https://query1.finance.yahoo.com/v1/finance/search",
                                          parameters: params, session: session))
    }

    static func tencent(_ term: String, session: URLSession) async throws -> [AssetMatch] {
        try decodeTencent(await load("https://smartbox.gtimg.cn/s3/", parameters: ["t": "all", "q": term],
                                     session: session))
    }

    private static func load(_ root: String, parameters: [String: String], session: URLSession) async throws -> Data {
        var components = URLComponents(string: root)!
        if !parameters.isEmpty {
            components.queryItems = parameters.sorted { $0.key < $1.key }.map { URLQueryItem(name: $0.key, value: $0.value) }
        }
        components.percentEncodedQuery = components.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B")
        guard let url = components.url else { throw URLError(.badURL) }
        var request = URLRequest(url: url, timeoutInterval: 5)
        request.setValue("Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 Safari/605.1.15",
                         forHTTPHeaderField: "User-Agent")
        let (data, response) = try await session.data(for: request, delegate: RedirectBlocker())
        guard let http = response as? HTTPURLResponse, http.statusCode == 200,
              response.url?.host == url.host, data.count <= 1_500_000 else { throw URLError(.badServerResponse) }
        return data
    }

    static func decodeYahoo(_ data: Data) throws -> [AssetMatch] {
        struct Row: Decodable {
            let symbol, quoteType, exchange, shortname, longname, currency: String?
        }
        struct Reply: Decodable { let quotes: [Row] }
        return try JSONDecoder().decode(Reply.self, from: data).quotes.compactMap { item -> AssetMatch? in
            guard let symbol = item.symbol?.uppercased(), let exchange = item.exchange,
                  let type = item.quoteType, let name = [item.longname, item.shortname].compactMap({ $0 })
                    .first(where: { !$0.isEmpty }) else { return nil }
            let market: String, currency: String, kind: String
            switch type {
            case "CRYPTOCURRENCY" where exchange == "CCC" && symbol.matchesCode(#"^[A-Z0-9]{2,12}-USD$"#):
                (market, currency, kind) = ("加密资产", "USD", "Crypto")
            case "CURRENCY" where exchange == "CCY" && symbol.matchesCode(#"^([A-Z]{3}){1,2}=X$"#):
                (market, currency, kind) = ("外汇", String(symbol.dropLast(2).suffix(3)), "Forex")
            case "EQUITY", "ETF", "MUTUALFUND":
                kind = type == "EQUITY" ? "Stock" : type == "ETF" ? "ETF" : "Fund"
                switch exchange {
                case "NMS", "NAS", "NGM", "NCM", "NYQ", "ASE", "PCX", "BTS", "PNK", "OQB", "OQX", "YHD", "CXI":
                    guard symbol.matchesCode(#"^[A-Z][A-Z0-9-]{0,14}$"#) else { return nil }
                    (market, currency) = ("美股", "USD")
                case "HKG":
                    guard symbol.matchesCode(#"^0?[0-9]{4}\.HK$"#),
                          !name.uppercased().hasSuffix("-U"), !name.uppercased().hasSuffix("-R"),
                          !(kind == "ETF" && (Int(symbol.dropLast(3)) ?? 0) >= 9000) else { return nil }
                    (market, currency) = ("港股", "HKD")
                case "SHH", "SHZ":
                    guard symbol.matchesCode(#"^[0-9]{6}\.(SS|SZ)$"#),
                          !symbol.hasPrefix("900"), !symbol.hasPrefix("200") else { return nil }
                    (market, currency) = (exchange == "SHH" ? "上海" : "深圳", "CNY")
                default: return nil
                }
            default: return nil
            }
            guard item.currency == nil || item.currency?.uppercased() == currency else { return nil }
            return .init(symbol: LedgerAsset.canonicalSymbol(symbol), name: name, assetType: kind, currency: currency,
                         market: market, source: "Yahoo Finance")
        }
    }

    static func decodeTencent(_ data: Data) throws -> [AssetMatch] {
        guard var raw = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines),
              raw.hasPrefix("v_hint=") else { throw URLError(.cannotParseResponse) }
        if raw.last == ";" { raw.removeLast() }
        let payload = try JSONDecoder().decode(String.self, from: Data(raw.dropFirst("v_hint=".count).utf8))
        return payload.split(separator: "^").compactMap { row -> AssetMatch? in
            let fields = row.components(separatedBy: "~")
            guard fields.count >= 5, !fields[2].isEmpty else { return nil }
            let code = fields[1].uppercased(), name = fields[2], flag = fields[4].uppercased()
            let market: String, currency: String, kind: String, symbol: String
            switch fields[0] {
            case "sh", "sz":
                guard code.matchesCode(#"^[0-9]{6}$"#) else { return nil }
                if flag.contains("ETF") { kind = "ETF" }
                else if flag.contains("LOF") { kind = "Fund" }
                else if flag == "GP-A" || flag == "GP-A-KCB" || flag == "GP-A-CYB" { kind = "Stock" }
                else { return nil }
                let sh = fields[0] == "sh"
                (market, currency, symbol) = (sh ? "上海" : "深圳", "CNY", code + (sh ? ".SS" : ".SZ"))
            case "jj":
                let foreign = ["美元", "港币", "港元", "美钞", "美汇", "欧元", "日元", "英镑", "澳元", "USD", "HKD", "EUR"]
                guard code.matchesCode(#"^[0-9]{6}$"#), flag.hasPrefix("KJ"),
                      name.contains("人民币") || !foreign.contains(where: name.uppercased().contains) else { return nil }
                (market, currency, kind, symbol) = ("场外", "CNY", "FundCN", code)
            case "hk":
                guard code.matchesCode(#"^0[0-9]{4}$"#), flag == "GP" else { return nil }
                // HK ETF counters can use another currency. Skip these ranges
                // here unless a more specific provider identifies the instrument.
                guard let n = Int(code), n > 0, !(2800...2849).contains(n), !(3000...3499).contains(n),
                      !(7200...7999).contains(n), !(9000...9199).contains(n) else { return nil }
                (market, currency, kind, symbol) = ("港股", "HKD", "Stock", LedgerAsset.canonicalSymbol(code + ".HK"))
            case "us":
                guard flag == "GP", code.matchesCode(#"^[A-Z]{1,8}\.(OQ|N|AM|PS|PK)$"#),
                      let base = code.split(separator: ".").first else { return nil }
                kind = name.uppercased().contains("ETF") ? "ETF" : "Stock"
                (market, currency, symbol) = ("美股", "USD", String(base))
            default: return nil
            }
            return .init(symbol: symbol, name: name, assetType: kind, currency: currency, market: market, source: "腾讯")
        }
    }
}

private extension String {
    func matchesCode(_ pattern: String) -> Bool {
        range(of: pattern, options: .regularExpression) != nil
    }
}

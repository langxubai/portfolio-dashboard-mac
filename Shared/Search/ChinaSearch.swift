import Foundation

/// Eastmoney's quote suggestions include both exchange instruments and fund NAVs.
/// Market and category must agree. A bare number alone cannot identify a security.
enum ChinaSearch {
    static func search(_ query: String, session: URLSession) async throws -> [AssetMatch] {
        let input = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !input.isEmpty else { return [] }
        let url = URL(string: "https://searchapi.eastmoney.com/api/suggest/get")!.appending(queryItems: [
            URLQueryItem(name: "input", value: input),
            URLQueryItem(name: "type", value: "14"),
            URLQueryItem(name: "count", value: "25")
        ])
        let request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 5)
        let (data, response) = try await session.data(for: request, delegate: RedirectBlocker())
        try Task.checkCancellation()
        guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw URLError(.badServerResponse) }
        return try matches(in: data)
    }

    static func matches(in data: Data) throws -> [AssetMatch] {
        guard data.count < 512_000,
              let root = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let table = root["QuotationCodeTable"] as? [String: Any],
              table["Status"] as? Int == 0 else { throw URLError(.cannotParseResponse) }
        if table["Data"] is NSNull, table["TotalCount"] as? Int == 0 { return [] }
        guard let rows = table["Data"] as? [[String: Any]] else { throw URLError(.cannotParseResponse) }
        return rows.compactMap { row -> AssetMatch? in
            guard let rawCode = row["Code"] as? String, let rawName = row["Name"] as? String,
                  let group = row["Classify"] as? String, let market = row["MktNum"] as? String else { return nil }
            let code = rawCode.uppercased()
            let name = rawName.trimmingCharacters(in: .whitespacesAndNewlines)
            let type = row["TypeUS"] as? String
            guard !name.isEmpty, name.unicodeScalars.count <= 255,
                  name.rangeOfCharacter(from: .controlCharacters) == nil else { return nil }
            func make(_ ticker: String, _ kind: String, _ currency: String, _ exchange: String) -> AssetMatch {
                AssetMatch(symbol: ticker, name: name, assetType: kind, currency: currency,
                           market: exchange, source: "东方财富")
            }
            let digits = code.utf8.allSatisfy { (48...57).contains($0) }
            switch (group, market) {
            case ("AStock", "0"), ("AStock", "1"), ("Fund", "0"), ("Fund", "1"):
                // 519xxx often has an additional subscription-code row with no trading price.
                guard digits, code.count == 6, !(group == "Fund" && code.hasPrefix("519")) else { return nil }
                let kind = group == "AStock" ? "Stock" : (name.uppercased().contains("ETF") ? "ETF" : "Fund")
                return make(code + (market == "1" ? ".SS" : ".SZ"), kind, "CNY", market == "1" ? "沪市" : "深市")
            case ("OTCFUND", "150"):
                // Eastmoney also exposes secondary listings of exchange ETFs as NAV rows.
                // Preserve OTC feeder funds (ETF联接). Never label foreign-currency units CNY.
                guard digits, code.count == 6 else { return nil }
                let upper = name.uppercased()
                if upper.contains("ETF") && !upper.contains("联接") && !upper.contains("连接")
                    && ["159", "51", "56", "58"].contains(where: code.hasPrefix) { return nil }
                let foreign = ["美元", "港币", "港元", "欧元", "英镑", "日元", "澳元", "USD", "HKD", "EUR"]
                guard upper.contains("人民币") || !foreign.contains(where: upper.contains) else { return nil }
                return make(code, "FundCN", "CNY", "场外基金")
            case ("HK", "116"):
                // The same issuer may have RMB (-R) and USD (-U) counters.
                guard digits, code.count == 5, code.hasPrefix("0"),
                      let number = Int(code), number > 0,
                      !name.uppercased().hasSuffix("-U"), !name.uppercased().hasSuffix("-R"),
                      type == "3" || type == "1" else { return nil }
                if type == "1" && (9000...9999).contains(number) { return nil }
                return make(String(format: "%04d.HK", number), type == "1" ? "ETF" : "Stock", "HKD", "港股")
            case ("UsStock", "105"), ("UsStock", "106"), ("UsStock", "107"):
                guard (1...8).contains(code.utf8.count), code.utf8.allSatisfy({ (65...90).contains($0) }),
                      ["1", "3", "5"].contains(type ?? ""), !name.uppercased().contains("ETN") else { return nil }
                return make(code, type == "5" ? "ETF" : "Stock", "USD", "美股")
            default:
                return nil
            }
        }
    }
}

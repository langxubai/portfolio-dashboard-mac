import Foundation

enum AssetSearch {
    enum Issue: LocalizedError {
        case input, unavailable
        var errorDescription: String? {
            switch self {
            case .input: return "请填写 1 至 80 个字符的名称或代码。"
            case .unavailable: return "暂时无法连接搜索服务，请稍后重试或手动填写。"
            }
        }
    }

    struct Terms {
        let raw: String
        let local: String
        let global: String
        let exactListing: String?

        var cryptoBase: String? {
            let code = global.uppercased()
            if code.range(of: #"^[A-Z0-9]{2,12}-USD$"#, options: .regularExpression) != nil {
                return String(code.dropLast(4))
            }
            // Ambiguous short names such as BTC and ETH can also refer to US ETFs.
            if ["BTC", "ETH", "SOL", "DOGE", "XRP", "LTC", "BCH", "ADA", "AVAX", "LINK"].contains(code) {
                return code
            }
            return ["BITCOIN": "BTC", "ETHEREUM": "ETH", "SOLANA": "SOL"][code]
        }

        init(_ input: String) throws {
            let query = input.trimmingCharacters(in: .whitespacesAndNewlines)
            guard (1...80).contains(query.unicodeScalars.count),
                  query.rangeOfCharacter(from: .controlCharacters) == nil else { throw Issue.input }
            raw = query
            var ticker = LedgerAsset.canonicalSymbol(query)
            if ticker.range(of: #"^(SH|SZ)[0-9]{6}$"#, options: .regularExpression) != nil {
                ticker = String(ticker.suffix(6)) + (ticker.hasPrefix("SH") ? ".SS" : ".SZ")
            } else if ticker.range(of: #"^HK[0-9]{1,5}$"#, options: .regularExpression) != nil {
                ticker = LedgerAsset.canonicalSymbol(ticker.dropFirst(2) + ".HK")
            }
            if ticker.range(of: #"^[0-9]{6}\.(SS|SZ)$"#, options: .regularExpression) != nil {
                exactListing = ticker
                local = String(ticker.prefix(6))
                global = ticker
            } else if ticker.range(of: #"^[0-9]{4,5}\.HK$"#, options: .regularExpression) != nil,
                      let hk = Int(ticker.dropLast(3)) {
                exactListing = ticker
                local = String(format: "%05d", hk)
                global = ticker
            } else {
                exactListing = nil
                local = query
                let alternative = ["比特币": "BTC-USD", "以太坊": "ETH-USD", "以太币": "ETH-USD", "狗狗币": "DOGE-USD"]
                global = alternative[query] ?? query
            }
        }
    }

    static func search(_ input: String) async throws -> [AssetMatch] {
        let terms = try Terms(input)
        let config = URLSessionConfiguration.ephemeral
        config.urlCache = nil
        config.httpCookieStorage = nil
        config.urlCredentialStorage = nil
        config.timeoutIntervalForResource = 6
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }
        return try await collect(terms, session: session)
    }

    private enum Reply {
        case provider([AssetMatch]?)
        case deadline
    }

    /// Stop waiting for the slowest service once useful matches have arrived.
    /// Rank by content and source, never by response order.
    static func collect(_ terms: Terms, session: URLSession) async throws -> [AssetMatch] {
        var all: [AssetMatch] = []
        var responded = false
        await withTaskGroup(of: Reply.self) { group in
            group.addTask { .provider(try? await ChinaSearch.search(terms.local, session: session)) }
            group.addTask { .provider(try? await QuoteSearch.tencent(terms.local, session: session)) }
            group.addTask { .provider(try? await QuoteSearch.yahoo(terms.global, session: session)) }
            var pending = 3
            if let base = terms.cryptoBase {
                group.addTask { .provider(try? await QuoteSearch.crypto(base, session: session)) }
                pending += 1
            }
            var waiting = false
            while pending > 0, let response = await group.next() {
                if Task.isCancelled { break }
                guard case .provider(let hits) = response else { break }
                pending -= 1
                guard let hits else { continue }
                responded = true
                all.append(contentsOf: hits)
                let hasRelevantCrypto = terms.cryptoBase.map { base in
                    all.contains { $0.symbol == base + "-USD" }
                } ?? true
                if !waiting && hasRelevantCrypto && !ranked(all, terms: terms).isEmpty {
                    waiting = true
                    group.addTask {
                        try? await Task.sleep(nanoseconds: 1_200_000_000)
                        return .deadline
                    }
                }
            }
            group.cancelAll()
        }
        try Task.checkCancellation()
        guard responded else { throw Issue.unavailable }
        return ranked(all, terms: terms)
    }

    static func ranked(_ rows: [AssetMatch], terms: Terms) -> [AssetMatch] {
        let uppercase = terms.raw.uppercased()
        let prefersEnglish = terms.exactListing == nil && uppercase.range(of: #"^[A-Z]"#, options: .regularExpression) != nil
        let numeric = uppercase.utf8.allSatisfy { (48...57).contains($0) }
        let target = LedgerAsset.canonicalSymbol(terms.global)
        let spot = terms.cryptoBase.map { $0 + "-USD" }
        func relevance(_ item: AssetMatch) -> Int {
            let symbol = item.id
            let name = item.name.uppercased()
            let code = symbol.split(separator: ".").first.map(String.init) ?? symbol
            if symbol == spot { return -1 }
            if symbol == target || name == uppercase { return 0 }
            if numeric && (code == uppercase || (symbol.hasSuffix(".HK") && Int(code) == Int(uppercase))) { return 1 }
            if symbol == uppercase + "-USD" || symbol == uppercase + "=X" { return 1 }
            if name.hasPrefix(uppercase) || symbol.hasPrefix(uppercase) { return 2 }
            if name.contains(uppercase) || symbol.contains(uppercase) { return 3 }
            return 4
        }
        func preference(_ row: AssetMatch) -> Int {
            if row.source == "Coinbase" { return -1 }
            if prefersEnglish && row.source == "Yahoo Finance" { return 0 }
            switch row.source {
            case "东方财富": return 1
            case "腾讯": return 2
            default: return 3
            }
        }
        var best: [String: (AssetMatch, Int)] = [:]
        for (index, row) in rows.enumerated() {
            guard !row.id.isEmpty, row.id.count <= 50, !row.name.isEmpty, row.name.unicodeScalars.count <= 255,
                  row.name.rangeOfCharacter(from: .controlCharacters) == nil,
                  terms.exactListing == nil || row.id == terms.exactListing else { continue }
            if let old = best[row.id]?.0, preference(old) <= preference(row) { continue }
            best[row.id] = (row, index)
        }
        return best.values.sorted { a, b in
            (relevance(a.0), preference(a.0), a.1) < (relevance(b.0), preference(b.0), b.1)
        }.prefix(30).map { $0.0 }
    }
}

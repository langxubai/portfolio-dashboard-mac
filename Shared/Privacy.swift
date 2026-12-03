import Foundation

enum LocalSettings {
    /// Simple KEY=value exports only. Never source a shell script.
    static func values(at file: URL, selecting keys: Set<String>) throws -> [String: String] {
        let text = try String(contentsOf: file, encoding: .utf8)
        var result: [String: String] = [:]
        for line in text.split(whereSeparator: \.isNewline) {
            let parts = line.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
            guard parts.count == 2 else { continue }
            let name = parts[0].trimmingCharacters(in: .whitespaces)
            guard keys.contains(name) else { continue }
            var value = parts[1].trimmingCharacters(in: .whitespaces)
            if value.count >= 2, let first = value.first, first == value.last, first == "'" || first == "\"" {
                value = String(value.dropFirst().dropLast())
            }
            if !value.isEmpty { result[name] = value }
        }
        return result
    }
}

struct ChatMessage: Codable, Identifiable {
    let id = UUID()
    let role: String
    let content: String

    enum CodingKeys: String, CodingKey { case role, content }

    static func context(_ history: [ChatMessage]) -> [ChatMessage] {
        var result = Array(history.suffix(13))
        while result.count > 1 && result.reduce(0, { $0 + $1.content.unicodeScalars.count }) > 36_000 {
            result.removeFirst(2)
        }
        return result
    }
}

struct ChatAllocation: Encodable {
    struct Row: Encodable {
        var symbol: String
        var currency: String
        var assetType: String
        var weightPct: Decimal?
        var quoteDay: String?
        var stale: Bool
        var incomplete: Bool
    }

    var scope = "人民币可估值持仓为分母，不含现金。按标的跨账户合并；权重为百分数。日期为 UTC。"
    var missingRows: Int
    var topThreePct: Decimal?
    var holdings: [Row]

    init(_ snapshot: PortfolioSnapshot, demo: Bool) {
        if demo { scope += " 演示数据，非真实持仓。" }
        let items = snapshot.holdings.filter { $0.quantity > 0 }
        missingRows = items.filter { $0.valueCNY == nil }.count
        let total = items.compactMap(\.valueCNY).reduce(Decimal.zero, +)
        func percent(_ value: Decimal) -> Decimal? {
            guard total > 0 else { return nil }
            var number = value / total * 100
            var result = Decimal()
            NSDecimalRound(&result, &number, 2, .plain)
            return result
        }
        let types = ["Stock", "ETF", "Fund", "FundCN", "Crypto", "Forex"]
        let groups = Dictionary(grouping: items) { item in
            if !types.contains(item.assetType) { return "hidden:" + item.assetID }
            return [item.symbol.uppercased(), item.currency, item.assetType].joined(separator: "|")
        }
        var ranked: [(row: Row, value: Decimal)] = []
        var anonymous = 0
        for key in groups.keys.sorted() {
            guard let group = groups[key], let item = group.first else { continue }
            var symbol = item.symbol.uppercased()
            let type = types.contains(item.assetType) ? item.assetType : "Custom"
            if type == "Custom" || symbol.range(of: "^[A-Z0-9^][A-Z0-9.^=_/-]{0,24}$", options: .regularExpression) == nil {
                anonymous += 1
                symbol = "匿名资产 \(anonymous)"
            }
            let currency = item.currency.range(of: "^[A-Z]{3}$", options: .regularExpression) == nil ? "未知" : item.currency
            let values = group.compactMap(\.valueCNY)
            let value = values.reduce(Decimal.zero, +)
            let day = group.compactMap(\.quoteDate).min().map { String($0.ISO8601Format().prefix(10)) }
            let row = Row(symbol: symbol, currency: currency, assetType: type,
                          weightPct: values.isEmpty ? nil : percent(value), quoteDay: day,
                          stale: group.contains { $0.stale || $0.quoteDate == nil }, incomplete: values.count < group.count)
            ranked.append((row, value))
        }
        ranked.sort { $0.value > $1.value }
        holdings = ranked.map(\.row)
        topThreePct = percent(ranked.prefix(3).reduce(Decimal.zero) { $0 + $1.value })
    }
}

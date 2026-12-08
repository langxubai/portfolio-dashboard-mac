import Foundation

struct DatabaseConfig: Codable, Equatable {
    let baseURL: URL
    let key: String
}

struct PortfolioSnapshot: Codable {
    var asOf: Date
    var holdings: [Holding]
    var records: [LedgerEntry]
    var performance: [ChartPoint]
    var warnings: [String]
    var accounts: [LedgerAccount] = []
    var assets: [LedgerAsset] = []
    // Keep scheduled trades out of current positions, but reserve their future sales.
    var scheduledRecords: [LedgerEntry] = []
    // Optional so snapshots written before 0.7.4 still decode with their text warnings.
    var warningDetails: [LedgerWarning]? = nil
    // Optional for older transfers. No realized history is different from zero profit.
    var realizedResults: [RealizedResult]? = nil
    var ratesToCNY: [String: Decimal]? = nil
    // A chart-only alternative when a positive carrying cost can fill a missing price.
    var estimatedPerformance: [ChartPoint]? = nil
    var historyStart: Date? = nil
    var historyEnd: Date? = nil
}

struct Holding: Identifiable, Codable {
    let id: String
    let assetID: String
    let account: String
    let symbol: String
    let name: String
    let assetType: String
    let currency: String
    let quantity: Decimal
    let averageCost: Decimal
    var price: Decimal?
    var fxToCNY: Decimal?
    var quoteDate: Date?
    var source: String?
    var stale: Bool
    var accountID: String = ""
    // A date-only quote has a trading day, not an instant at midnight UTC.
    var quoteDay: String? = nil
    var valueCNY: Decimal? {
        guard let price, let fxToCNY else { return nil }
        return quantity * price * fxToCNY
    }
    var pnlCNY: Decimal? {
        guard let price, let fxToCNY else { return nil }
        return quantity * (price - averageCost) * fxToCNY
    }
}

struct LedgerEntry: Identifiable, Codable, Hashable {
    let id: String
    let accountID: String
    let assetID: String
    let date: Date
    let account: String
    let symbol: String
    let name: String
    let tradeType: String
    let currency: String
    let quantity: Decimal
    let price: Decimal
}

struct ChartPoint: Identifiable, Codable {
    let date: Date
    let valueCNY: Decimal
    let returnPct: Double
    var segment: Int = 0
    var estimated: Bool = false
    var id: Date { date }
}

extension ChartPoint {
    init(from decoder: Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        date = try fields.decode(Date.self, forKey: .date)
        valueCNY = try fields.decode(Decimal.self, forKey: .valueCNY)
        returnPct = try fields.decode(Double.self, forKey: .returnPct)
        segment = try fields.decodeIfPresent(Int.self, forKey: .segment) ?? 0
        estimated = try fields.decodeIfPresent(Bool.self, forKey: .estimated) ?? false
    }
}

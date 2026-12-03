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
    var valueCNY: Decimal? {
        guard let price, let fxToCNY else { return nil }
        return quantity * price * fxToCNY
    }
    var pnlCNY: Decimal? {
        guard let price, let fxToCNY else { return nil }
        return quantity * (price - averageCost) * fxToCNY
    }
}

struct LedgerEntry: Identifiable, Codable {
    let id: String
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
    var id: Date { date }
}

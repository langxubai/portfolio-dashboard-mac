import Foundation

struct LedgerAccount: Identifiable, Codable, Hashable {
    let id: String
    var name: String
    var currency: String
    var transactionCount: Int = 0
}

struct LedgerAsset: Identifiable, Codable, Hashable {
    let id: String
    let symbol: String
    let name: String
    let assetType: String
    let currency: String
}

struct NewTrade: Identifiable, Codable, Hashable {
    let id: String
    let accountID: String
    let assetID: String
    let tradeType: String
    let tradeTime: Date
    let quantity: Decimal
    let price: Decimal
}

enum LedgerChange: Codable, Hashable {
    case createAccount(LedgerAccount)
    case updateAccount(before: LedgerAccount, after: LedgerAccount)
    case deleteAccount(LedgerAccount)
    case record(NewTrade)
}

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

    static let supportedTypes = ["Stock", "ETF", "FundCN", "Fund", "Crypto", "Forex", "Custom"]

    /// Keep legacy rows intact. Compare aliases and write new codes using the same spelling.
    static func canonicalSymbol(_ symbol: String) -> String {
        let code = symbol.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        if code.hasSuffix(".HK") {
            let digits = code.dropLast(3)
            if (1...5).contains(digits.count), digits.utf8.allSatisfy({ (48...57).contains($0) }),
               let number = Int(digits) {
                return String(format: "%04d.HK", number)
            }
        }
        if code.hasSuffix(".SH"), code.utf8.count == 9,
           code.utf8.prefix(6).allSatisfy({ (48...57).contains($0) }) {
            return code.dropLast(3) + ".SS"
        }
        return code
    }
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
    case createAsset(LedgerAsset)
    case createAccount(LedgerAccount)
    case updateAccount(before: LedgerAccount, after: LedgerAccount)
    case deleteAccount(LedgerAccount)
    case record(NewTrade)
    case updateTrade(before: LedgerEntry, after: NewTrade)
}

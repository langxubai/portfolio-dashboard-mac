import Foundation

struct AssetMatch: Hashable, Identifiable {
    let symbol: String
    let name: String
    let assetType: String
    let currency: String
    let market: String
    let source: String

    var id: String { LedgerAsset.canonicalSymbol(symbol) }
}

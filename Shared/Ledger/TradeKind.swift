import Foundation

/// The raw values are persisted in transactions.trade_type. Never infer a
/// distribution from a shortfall, a zero price, or a legacy cash dividend.
enum TradeKind: String, CaseIterable {
    case buy = "BUY", sell = "SELL", dividend = "DIVIDEND"
    case shareDividend = "SHARE_DIVIDEND", reinvest = "REINVEST", gift = "GIFT"

    var title: String {
        switch self {
        case .buy: "买入"
        case .sell: "卖出"
        case .dividend: "现金分红"
        case .shareDividend: "份额分红"
        case .reinvest: "红利再投"
        case .gift: "免费获赠"
        }
    }

    var dividendShares: Bool { self == .shareDividend || self == .reinvest }
    var isQuantityOnly: Bool { self == .shareDividend || self == .gift }
    var localOnly: Bool { self == .gift || dividendShares }
    var addsShares: Bool { self == .buy || dividendShares || self == .gift }

    /// Allow archived zero-price buys/sales as before, without treating them as dividends.
    func validPositionEntry(price: Decimal, quantity: Decimal) -> Bool {
        guard quantity.isFinite, quantity > 0, price.isFinite else { return false }
        switch self {
        case .shareDividend, .gift: return price == 0
        case .reinvest: return price > 0
        case .buy, .sell: return price >= 0
        case .dividend: return false
        }
    }
}

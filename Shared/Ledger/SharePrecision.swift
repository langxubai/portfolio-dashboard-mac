import Foundation

/// Applied to the remainder of a sale only. Never round the actual order or cash flow.
struct SharePrecision {
    static let threshold = Decimal(sign: .plus, exponent: -6, significand: 1)
    private let usesTolerance: Bool

    init(assetType: String?) {
        switch assetType {
        case "Stock", "ETF", "Fund", "FundCN", "Custom": usesTolerance = true
        default: usesTolerance = false
        }
    }

    /// Keep an intentionally tiny position exact. An empty account can never sell.
    func normalized(_ remainder: Decimal, beforeSale balance: Decimal) -> Decimal {
        guard usesTolerance, balance >= Self.threshold, abs(remainder) < Self.threshold else {
            return remainder
        }
        return 0
    }

    func requiredReserve(_ required: Decimal) -> Decimal {
        guard usesTolerance, required > 0 else { return required }
        return max(required, Self.threshold)
    }
}

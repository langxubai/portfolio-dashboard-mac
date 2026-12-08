import Foundation

/// Keep day-only values on their original calendar day, even on a Mac abroad.
struct HoldingQuoteTime {
    let day: String
    let clock: String?
    let detail: String

    init(_ holding: Holding, timeZone: TimeZone = .autoupdatingCurrent) {
        guard holding.price != nil, let date = holding.quoteDate else {
            day = holding.price == nil ? "缺价" : "时间未知"
            clock = nil
            detail = day
            return
        }

        // Fund NAVs and backfilled manual prices use synthetic times internally.
        if let original = holding.quoteDay {
            day = original
        } else if holding.assetType == "Custom" ||
                    (holding.assetType == "FundCN" && !MarketQuotes.isIntradaySource(holding.source ?? "")) {
            day = ManualPriceDay.key(date)
        } else {
            let style = Date.ISO8601FormatStyle(timeZone: timeZone)
            day = date.formatted(style.year().month().day())
            let time = date.formatted(style.time(includingFractionalSeconds: false))
            clock = String(time.prefix(5))
            detail = day + " " + time + " · " + timeZone.identifier
            return
        }
        clock = nil
        detail = day
    }
}

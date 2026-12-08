import Foundation

extension MarketQuote {
    /// Apply the same market-time ordering in the UI and in SQLite. Within
    /// a minute the same feed may revise its current, still-open bar.
    func canReplace(price oldPrice: Decimal?, date oldDate: Date?, source oldSource: String?, now: Date) -> Bool {
        guard date <= now, date.timeIntervalSince1970 > 0, price.isFinite, price > 0 else { return false }
        guard let oldDate, let oldPrice, oldDate <= now, oldPrice > 0 else { return true }
        if oldDate != date { return date > oldDate }
        guard let oldSource, oldSource != source else { return true }
        let prior = MarketQuote(price: oldPrice, date: oldDate, source: oldSource)
        return MarketQuotes.preferred(prior, self, now: now) == self
    }

    /// Never put an extended-session observation in a closing-price series.
    /// Legacy exchange ETFs tracked as FundCN retain their separate NAV history.
    func canSampleDay(for asset: MarketAsset) -> Bool {
        guard asset.assetType != "Custom" else { return false }
        if asset.assetType == "FundCN", MarketQuotes.isIntradaySource(source) { return false }
        // The feed may omit trading periods for an earlier day. Even an
        // unlabeled minute bar cannot safely stand in for the closing print.
        return source != "Yahoo 分钟行情" && source != "Yahoo 盘前分钟" && source != "Yahoo 盘后分钟"
    }
}

import Foundation

/// One actionable row. IDs refer to the same snapshot, including closed positions.
struct LedgerWarning: Codable, Equatable {
    enum Kind: String, Codable, CaseIterable {
        case oversold, invalidTrade, missingLink, cachedHistory, valuationGap
        case missingPrice, missingRate, staleRate

        var title: String {
            switch self {
            case .oversold: "卖出数量超出持仓"
            case .invalidTrade: "交易数据异常"
            case .missingLink: "交易缺少账户或资产关联"
            case .cachedHistory: "历史行情沿用上次成功的数据"
            case .valuationGap: "部分日期缺少完整估值"
            case .missingPrice: "持仓缺少报价"
            case .missingRate: "持仓缺少汇率"
            case .staleRate: "持仓使用较早的参考汇率"
            }
        }

        var guidance: String {
            switch self {
            case .oversold: "估值按当时可用份额计算。请核对账户、买卖方向、数量、时间及是否有遗漏或重复。"
            case .invalidTrade: "未纳入估值。请核对交易方向、数量和价格。"
            case .missingLink: "已跳过这些流水。请按交易编号核对原始账本。"
            case .cachedHistory: "请检查历史行情的覆盖范围与更新状态。"
            case .valuationGap: "图中可按持仓成本估算缺价日。仍无法估值时曲线断开，两侧数据均保留。下方统计缺少原始数据的估值日。"
            case .missingPrice: "相关仓位未计入总额。请核对资产代码或补录手工价格。"
            case .missingRate: "相关仓位未计入总额。请核对币种并刷新汇率。"
            case .staleRate: "相关仓位仍按已有汇率估值。请刷新汇率。"
            }
        }
    }

    let kind: Kind
    let assetID: String?
    var accountID: String? = nil
    let detail: String
    var hasPriceGap = false

    static func summaries(_ issues: [LedgerWarning]) -> [String] {
        let kinds = Set(issues.map(\.kind))
        return Kind.allCases.filter(kinds.contains).map(\.title)
    }

    static func tradeTime(_ date: Date) -> String {
        let style = Date.ISO8601FormatStyle(timeZone: .current)
        return date.formatted(style.year().month().day()) + " " +
            date.formatted(style.time(includingFractionalSeconds: false))
    }
}

extension PortfolioSnapshot {
    /// Live quotes can fill a missing price or rate after the ledger was read.
    /// The historical series still reflects the original snapshot until rebuilt.
    mutating func reconcileHoldingWarnings(freshRates: Set<String> = []) {
        guard var issues = warningDetails, !issues.isEmpty else { return }
        let byID = Dictionary(uniqueKeysWithValues: holdings.map { ($0.id, $0) })
        issues.removeAll { issue in
            guard let asset = issue.assetID, let account = issue.accountID,
                  let holding = byID[account + "/" + asset] else { return false }
            switch issue.kind {
            case .missingPrice: return holding.price != nil
            case .missingRate: return holding.fxToCNY != nil
            case .staleRate: return freshRates.contains(holding.currency)
            default: return false
            }
        }
        warningDetails = issues
        warnings = LedgerWarning.summaries(issues)
    }
}

/// Timeline keys arrive in order. Keep the first and last affected day and
/// count each day only once, even when both a trade and a position lack FX.
struct ValuationGaps {
    private struct Days {
        let first: String
        var last: String
        var count: Int

        var text: String {
            count == 1 ? first : "\(first) 至 \(last) 期间共 \(count) 个估值日"
        }
    }

    private var price: [String: Days] = [:]
    private var rate: [String: Days] = [:]

    mutating func record(_ id: String, day: String, missingPrice: Bool = false, missingRate: Bool = false) {
        func add(_ data: inout [String: Days]) {
            guard var days = data[id] else {
                data[id] = Days(first: day, last: day, count: 1)
                return
            }
            guard days.last != day else { return }
            days.last = day
            days.count += 1
            data[id] = days
        }
        if missingPrice { add(&price) }
        if missingRate { add(&rate) }
    }

    func warnings(for assets: [String: LedgerData.Asset]) -> [LedgerWarning] {
        Set(price.keys).union(rate.keys).sorted().map { id in
            let asset = assets[id]
            var notes: [String] = []
            if let days = price[id] {
                notes.append(days.text + (asset?.assetType == "Custom" ? " 缺手工价格" : " 缺历史价格"))
            }
            if let days = rate[id] {
                notes.append(days.text + " 缺 \(asset?.currency.uppercased() ?? "原币")/CNY 汇率")
            }
            return LedgerWarning(kind: .valuationGap, assetID: id, detail: notes.joined(separator: " · "),
                                 hasPriceGap: price[id] != nil)
        }
    }
}

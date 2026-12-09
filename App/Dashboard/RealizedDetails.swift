import SwiftUI

/// The full ledger is independent of the range selected in the history chart.
struct RealizedDetails: View {
    let totals: PortfolioOverview
    let inspect: (WarningTarget) -> Void
    private let amountWidth: CGFloat = 142
    private let rateWidth: CGFloat = 94

    var body: some View {
        BoardPanel {
            HStack(alignment: .firstTextBaseline, spacing: 10) {
                Text("已实现收益明细").font(.headline)
                Text("全部期间 · 含已清仓资产").foregroundStyle(.secondary)
                Spacer(minLength: 0)
                if !totals.realizedLines.isEmpty {
                    Text("\(totals.realizedAssetCount) / \(totals.realizedLines.count) 项资产可计算收益率")
                        .foregroundStyle(.secondary)
                    if totals.unpricedReturnCount > 0 {
                        Text("\(totals.unpricedReturnCount) 笔只计金额").foregroundStyle(.orange)
                    }
                }
            }.font(.callout)

            if totals.realizedLines.isEmpty {
                Text("暂无已实现收益。记录卖出、现金分红或红利再投后，可在这里查看明细。")
                    .foregroundStyle(.secondary)
            } else {
                LazyVStack(alignment: .leading, spacing: 0, pinnedViews: [.sectionHeaders]) {
                    Section {
                        ForEach(totals.realizedLines) { line in
                            assetRow(line).padding(.vertical, 11)
                            Divider()
                        }
                    } header: {
                        columnHeaders
                    }
                }
                Text("各资产按卖出和分红对应的成本合计加权。悬停综合收益率可查看原币成本。0% 仍参与加权。")
                    .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private var columnHeaders: some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                Text("资产 · 点击代码查看交易").frame(maxWidth: .infinity, alignment: .leading)
                Text("已实现盈亏 · 原币").frame(width: amountWidth, alignment: .trailing)
                ForEach(["卖出收益率", "分红收益率", "综合收益率"], id: \.self) { title in
                    Text(title).frame(width: rateWidth, alignment: .trailing)
                }
            }
            .font(.callout).foregroundStyle(.secondary).padding(.vertical, 9)
            Divider()
        }.background(.background)
    }

    private func assetRow(_ line: RealizedLine) -> some View {
        let asset = line.asset
        let result = line.result
        let amount = (result.profit > 0 ? "+" : "") + BoardStyle.number(result.profit, maxDigits: 6)
        return VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 10) {
                VStack(alignment: .leading, spacing: 3) {
                    Button {
                        inspect(WarningTarget(page: .records, symbol: asset.symbol, accountID: nil))
                    } label: {
                        Text(asset.symbol).fontWeight(.semibold).foregroundStyle(.link).lineLimit(1)
                    }
                    .buttonStyle(.plain)
                    .help("查看 " + asset.name + " 的交易记录")
                    if !asset.name.isEmpty && asset.name != asset.symbol {
                        Text(asset.name).font(.callout).foregroundStyle(.secondary)
                            .lineLimit(2).help(asset.name)
                    }
                }.frame(maxWidth: .infinity, alignment: .leading)
                Text(amount + " " + result.currency)
                    .foregroundStyle(BoardStyle.tone(result.profit))
                    .lineLimit(1).minimumScaleFactor(0.75).frame(width: amountWidth, alignment: .trailing)
                    .help("\(result.profit) " + result.currency)
                rate(result.saleRate)
                rate(result.dividendRate)
                rate(result.rate).fontWeight(.semibold)
                    .help(result.returnBasis.map { "加权成本 \(BoardStyle.number($0, maxDigits: 8)) \(result.currency)" }
                          ?? "缺少加权成本")
            }.monospacedDigit()
            if result.hasSplit {
                if let paid = result.paidProfit, result.rate != nil {
                    let other = result.profit - paid
                    let mixed = result.mixedCount ?? 0
                    let note = mixed > 0 ? " · \(mixed) 笔按持仓比例分摊" : ""
                    Text("自购盈亏 \(BoardStyle.number(paid, maxDigits: 8)) \(result.currency) · 只计金额 \(BoardStyle.number(other, maxDigits: 8)) \(result.currency)" + note)
                        .foregroundStyle(.secondary).monospacedDigit()
                        .fixedSize(horizontal: false, vertical: true)
                }
                if result.missingCostCount > 0 {
                    let zero = result.zeroOpeningCount ?? 0
                    let missing = result.missingCostCount - zero
                    let reasons = [zero > 0 ? "\(zero) 笔仅有零成本份额" : nil,
                                   missing > 0 ? "\(missing) 笔缺少有效成本" : nil].compactMap { $0 }
                    Text(reasons.joined(separator: "，") + "，未计入收益率。")
                        .foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
                }
            }
        }
    }

    private func rate(_ value: Decimal?) -> some View {
        Text(value.map { BoardStyle.percent(NSDecimalNumber(decimal: $0).doubleValue, signed: true) } ?? "—")
            .foregroundStyle(BoardStyle.tone(value)).lineLimit(1).minimumScaleFactor(0.75)
            .frame(width: rateWidth, alignment: .trailing)
    }
}

import SwiftUI
import Charts

struct OverviewView: View {
    let snapshot: PortfolioSnapshot
    let inspect: (WarningTarget) -> Void

    var body: some View {
        let totals = snapshot.overview
        let valued = snapshot.holdings.filter { $0.valueCNY != nil }
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                OverviewMetrics(totals: totals, valued: valued.count, all: snapshot.holdings.count,
                                stale: valued.filter(\.stale).count, asOf: snapshot.asOf)
                if !totals.realizedLines.isEmpty {
                    RealizedDetails(totals: totals, inspect: inspect)
                }
                SnapshotWarnings(snapshot: snapshot, inspect: inspect)
                ViewThatFits(in: .horizontal) {
                    HStack(alignment: .top, spacing: 16) {
                        AllocationPanel(assets: totals.assets, holdings: valued).frame(minWidth: 366)
                        ProfitPanel(assets: totals.assets).frame(minWidth: 366)
                    }
                    VStack(spacing: 16) {
                        AllocationPanel(assets: totals.assets, holdings: valued)
                        ProfitPanel(assets: totals.assets)
                    }
                }
                HistoryPanel(snapshot: snapshot, compact: true)
            }.padding(22)
        }
    }
}

private struct OverviewMetrics: View {
    let totals: PortfolioOverview
    let valued: Int
    let all: Int
    let stale: Int
    let asOf: Date
    @State private var explaining = false

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .center, spacing: 20) {
                VStack(alignment: .leading, spacing: 5) {
                    BoardMetric(title: "持仓市值 · CNY", value: BoardStyle.number(totals.valueCNY), prominent: true)
                    HStack(spacing: 8) {
                        Text("总盈亏").foregroundStyle(.secondary)
                        Text(BoardStyle.signed(totals.totalProfitCNY))
                            .monospacedDigit().fontWeight(.semibold)
                            .foregroundStyle(BoardStyle.tone(totals.totalProfitCNY))
                    }.font(.callout).lineLimit(1).minimumScaleFactor(0.75)
                }.frame(maxWidth: .infinity, alignment: .leading)
                profitMetric("未实现盈亏 · CNY", amount: totals.unrealizedCNY,
                             label: "当前持仓收益率", rate: totals.currentReturn)
                profitMetric(totals.missingRealizedFX.isEmpty ? "累计已实现盈亏 · CNY" : "已实现盈亏小计 · CNY",
                             amount: totals.realizedCNY, label: "已实现收益率", rate: totals.realizedReturn)
            }
            HStack(spacing: 12) {
                Text("已估值 \(valued) / \(all) 笔持仓")
                if stale > 0 { Text("\(stale) 笔使用旧行情").foregroundStyle(.orange) }
                Spacer(minLength: 0)
                Text("同步于 " + BoardStyle.time(asOf)).monospacedDigit()
                Button {
                    explaining.toggle()
                } label: {
                    Label("计算说明", systemImage: "info.circle")
                }.buttonStyle(.link)
                    .popover(isPresented: $explaining) { explanation }
            }
            .font(.callout).foregroundStyle(.secondary)
            if valued < all {
                Text("市值、持仓收益率和两张分布图仅包含有价格及汇率的持仓。")
                    .font(.callout).foregroundStyle(.secondary)
            }
            if totals.realizedWeightUnavailable {
                Text("缺少加权所需的成本或汇率，已实现收益率暂时留空。请刷新账本和汇率。")
                    .font(.callout).foregroundStyle(.orange)
            }
            if !totals.missingRealizedFX.isEmpty {
                Text("缺少 \(totals.missingRealizedFX.joined(separator: "、")) 汇率，相关已实现盈亏未计入人民币金额。")
                    .font(.callout).foregroundStyle(.orange)
            }
        }.padding(.horizontal, 4).padding(.vertical, 4)
    }

    private func profitMetric(_ title: String, amount: Decimal?, label: String, rate: Double?) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            BoardMetric(title: title, value: BoardStyle.signed(amount), color: BoardStyle.tone(amount))
            HStack(spacing: 8) {
                Text(label).foregroundStyle(.secondary)
                Text(rate.map { BoardStyle.percent($0, signed: true) } ?? "—")
                    .monospacedDigit().fontWeight(.semibold)
                    .foregroundStyle(BoardStyle.tone(rate.map { Decimal($0) }))
            }.font(.callout).lineLimit(1).minimumScaleFactor(0.75)
        }.frame(maxWidth: .infinity, alignment: .leading)
    }

    private var explanation: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("收益计算说明").font(.headline)
            Text("总盈亏为累计已实现盈亏与当前未实现盈亏之和，缺价或缺汇率时留空。当前持仓收益率为可估值持仓的未实现盈亏合计除以对应持仓成本。金额按当前可用参考汇率折算成人民币。")
            Text("已实现盈亏包含全部卖出损益和现金分红。计算收益率时，每个账户按交易前的自购与零成本份额比例分摊卖出收入和分红，只用自购部分计算。")
            Text("单项资产的综合收益率为卖出收益率加历次分红收益率。分批卖出按每次卖出的成本加权。")
            Text("资产之间按卖出和分红对应的成本合计加权。每笔成本为当时的持仓均价乘以卖出或参与分红的份额。跨币种时按当前参考汇率折算。")
            Text("免费获赠和零价买入只计金额。份额分红按原比例增加两类份额，摊薄均价。红利再投先分摊现金分红，再把全部再投份额和成交额计入自购部分。")
            Text("历史曲线按日计算，持仓指标使用最新可用报价。")
                .foregroundStyle(.secondary)
        }
        .frame(width: 346, alignment: .leading).fixedSize(horizontal: false, vertical: true).padding(18)
    }
}

private struct RealizedDetails: View {
    let totals: PortfolioOverview
    let inspect: (WarningTarget) -> Void
    @State private var expanded = false

    var body: some View {
        DisclosureGroup(isExpanded: $expanded) {
            if expanded {
                VStack(alignment: .leading, spacing: 10) {
                    HStack(spacing: 10) {
                        Text("资产 · 点击代码查看交易").frame(maxWidth: .infinity, alignment: .leading)
                        Text("已实现盈亏 · 原币").frame(width: 142, alignment: .trailing)
                        ForEach(["卖出收益率", "分红收益率", "综合收益率"], id: \.self) { title in
                            Text(title).frame(width: 94, alignment: .trailing)
                        }
                    }.foregroundStyle(.secondary)
                    ForEach(totals.realizedLines) { line in
                        Divider()
                        assetRow(line)
                    }
                    Text("各资产按卖出和分红对应的成本合计加权。悬停综合收益率可查看原币成本。0% 仍参与加权。")
                        .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }.padding(.top, 10)
            }
        } label: {
            HStack {
                Text("已实现收益明细").fontWeight(.medium)
                Text("\(totals.realizedAssetCount) / \(totals.realizedLines.count) 项资产可计算收益率")
                    .foregroundStyle(.secondary)
                if totals.unpricedReturnCount > 0 {
                    Text("· \(totals.unpricedReturnCount) 笔只计金额").foregroundStyle(.orange)
                }
            }
        }
        .font(.callout).padding(.horizontal, 14).padding(.vertical, 10)
        .background(.quaternary.opacity(0.45), in: RoundedRectangle(cornerRadius: 10))
    }

    private func assetRow(_ line: RealizedLine) -> some View {
        let asset = line.asset
        let result = line.result
        let amount = (result.profit > 0 ? "+" : "") + BoardStyle.number(result.profit, maxDigits: 6)
        return VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 10) {
                Button {
                    inspect(WarningTarget(page: .records, symbol: asset.symbol, accountID: nil))
                } label: {
                    Text(asset.symbol).fontWeight(.semibold).lineLimit(1)
                }.buttonStyle(.link).help("查看 " + asset.name + " 的交易记录")
                if asset.name != asset.symbol {
                    Text(asset.name).foregroundStyle(.secondary).lineLimit(1).help(asset.name)
                }
                Spacer(minLength: 0)
                Text(amount + " " + result.currency)
                    .foregroundStyle(BoardStyle.tone(result.profit))
                    .lineLimit(1).minimumScaleFactor(0.75).frame(width: 142, alignment: .trailing)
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
            .frame(width: 94, alignment: .trailing)
    }
}

private struct AllocationItem: Identifiable {
    let id: String
    let title: String
    let amount: Decimal
    var value: Double { NSDecimalNumber(decimal: amount).doubleValue }
}

private enum Breakdown: String, CaseIterable {
    case asset = "资产", type = "类型", currency = "币种"

    func items(assets: [AssetExposure], holdings: [Holding]) -> [AllocationItem] {
        let items: [AllocationItem]
        if self == .asset {
            items = assets.filter { $0.valueCNY > 0 }.map {
                AllocationItem(id: $0.id, title: $0.overviewTitle, amount: $0.valueCNY)
            }
        } else {
            var amounts: [String: Decimal] = [:]
            for position in holdings {
                guard let value = position.valueCNY, value > 0 else { continue }
                let key = self == .type ? BoardStyle.assetName(position.assetType) : position.currency
                amounts[key, default: 0] += value
            }
            items = amounts.map { AllocationItem(id: $0.key, title: $0.key, amount: $0.value) }
        }
        return items.sorted {
            if $0.amount == $1.amount { return ($0.title, $0.id) < ($1.title, $1.id) }
            return $0.amount > $1.amount
        }
    }
}

private extension AssetExposure {
    var overviewTitle: String { name.isEmpty || name == symbol ? symbol : symbol + " · " + name }
}

private struct AllocationPanel: View {
    let assets: [AssetExposure]
    let holdings: [Holding]
    @State private var breakdown: Breakdown = .asset
    @State private var highlighted: String?

    var body: some View {
        let items = breakdown.items(assets: assets, holdings: holdings)
        let total = items.reduce(Decimal.zero) { $0 + $1.amount }
        BoardPanel {
            HStack {
                Text("市值占比").font(.headline)
                Spacer()
                Picker("按类别查看", selection: $breakdown) {
                    ForEach(Breakdown.allCases, id: \.self) { type in Text(type.rawValue).tag(type) }
                }
                .labelsHidden().pickerStyle(.segmented).frame(width: 170)
            }.frame(height: 22)
            if items.isEmpty {
                Text("尚无可计算占比的持仓").foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, minHeight: 196)
            } else {
                HStack(spacing: 16) {
                    Chart(items.indices, id: \.self) { index in
                        let item = items[index]
                        SectorMark(angle: .value("市值", item.value), innerRadius: .ratio(0),
                                   angularInset: items.count <= 1 || items.count > 10 ? 0 : 0.45)
                            .foregroundStyle(color(index))
                            .opacity(highlighted == nil || highlighted == item.id ? 1 : 0.35)
                            .accessibilityLabel(item.title)
                            .accessibilityValue(share(item, total))
                    }
                    .chartLegend(.hidden)
                    .aspectRatio(1, contentMode: .fit)
                    .frame(minWidth: 124, idealWidth: 164, maxWidth: 194)
                    ScrollView {
                        LazyVStack(spacing: 0) {
                            ForEach(items.indices, id: \.self) { index in
                                let item = items[index]
                                HStack(spacing: 7) {
                                    Circle().fill(color(index)).frame(width: 8, height: 8)
                                    Text(item.title).lineLimit(1)
                                    Spacer(minLength: 2)
                                    Text(share(item, total)).fixedSize().monospacedDigit()
                                        .fontWeight(.medium)
                                }
                                .frame(height: 28).contentShape(Rectangle())
                                .help(item.title + " · ¥" + BoardStyle.number(item.amount))
                                .onHover { inside in
                                    if inside { highlighted = item.id }
                                    else if highlighted == item.id { highlighted = nil }
                                }
                            }
                        }.padding(.trailing, 5)
                    }.frame(minWidth: 145, maxWidth: .infinity)
                }.frame(height: 196)
            }
        }
        .onChange(of: breakdown) { highlighted = nil }
        .onChange(of: items.map(\.id)) { highlighted = nil }
    }

    private func color(_ index: Int) -> Color {
        if BoardStyle.palette.indices.contains(index) { return BoardStyle.palette[index] }
        return Color(hue: (Double(index) * 0.618034).truncatingRemainder(dividingBy: 1),
                     saturation: 0.56, brightness: 0.79)
    }

    private func share(_ item: AllocationItem, _ total: Decimal) -> String {
        let fraction = NSDecimalNumber(decimal: item.amount / total).doubleValue
        return fraction < 0.0005 ? "<0.1%" : BoardStyle.percent(fraction)
    }
}

private struct ProfitPanel: View {
    let assets: [AssetExposure]

    var body: some View {
        let rows = assets.sorted {
            if $0.pnlCNY == $1.pnlCNY { return ($0.symbol, $0.id) < ($1.symbol, $1.id) }
            return $0.pnlCNY > $1.pnlCNY
        }
        BoardPanel {
            HStack {
                Text("各资产未实现盈亏").font(.headline)
                Spacer()
                Text("\(rows.count) 项 · CNY").font(.callout).foregroundStyle(.secondary)
            }.frame(height: 22)
            if rows.isEmpty {
                Text("尚无可估值的持仓").foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, minHeight: 196)
            } else {
                let high = max(0, NSDecimalNumber(decimal: rows.first!.pnlCNY).doubleValue)
                let low = min(0, NSDecimalNumber(decimal: rows.last!.pnlCNY).doubleValue)
                let domain = low...(high == low ? 1 : high)
                ScrollView {
                    LazyVStack(spacing: 0) {
                        ForEach(rows) { row in
                            profitRow(row, domain: domain)
                        }
                    }.padding(.trailing, 5)
                }.frame(height: 196)
            }
        }
    }

    // One common scale and zero line, with a fixed label column on each side.
    // The full name and exact CNY amount remain available for very short bars.
    private func profitRow(_ asset: AssetExposure, domain: ClosedRange<Double>) -> some View {
        let value = NSDecimalNumber(decimal: asset.pnlCNY).doubleValue
        let color = BoardStyle.tone(asset.pnlCNY)
        let amount = BoardStyle.signed(asset.pnlCNY)
        return HStack(spacing: 8) {
            Text(asset.overviewTitle).lineLimit(1).frame(width: 95, alignment: .leading)
            Chart {
                RuleMark(x: .value("盈亏平衡", 0.0))
                    .foregroundStyle(.secondary.opacity(0.45))
                BarMark(xStart: .value("起点", 0.0), xEnd: .value("未实现盈亏", value),
                        y: .value("资产", asset.id), height: .fixed(12))
                    .foregroundStyle(color).cornerRadius(2)
            }
            .chartXScale(domain: domain)
            .chartXAxis(.hidden).chartYAxis(.hidden)
            .accessibilityHidden(true)
            Text(amount).monospacedDigit().fontWeight(.medium)
                .lineLimit(1).minimumScaleFactor(0.7).foregroundStyle(color)
                .frame(width: 97, alignment: .trailing)
        }
        .frame(height: 28)
        .help(asset.overviewTitle + " · " + amount + " CNY")
        .accessibilityElement(children: .combine)
    }
}

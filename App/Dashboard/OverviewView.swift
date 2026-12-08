import SwiftUI
import Charts

private struct AllocationItem: Identifiable {
    let title: String
    let amount: Decimal
    var id: String { title }
}

private enum Breakdown: String, CaseIterable {
    case type = "类型", currency = "币种"

    func items(_ holdings: [Holding]) -> [AllocationItem] {
        var amounts: [String: Decimal] = [:]
        for position in holdings {
            guard let value = position.valueCNY, value > 0 else { continue }
            let key = self == .type ? BoardStyle.assetName(position.assetType) : position.currency
            amounts[key, default: 0] += value
        }
        var sorted: [AllocationItem] = amounts.map { AllocationItem(title: $0.key, amount: $0.value) }
        sorted.sort { left, right in
            if left.amount == right.amount { return left.title < right.title }
            return left.amount > right.amount
        }
        if sorted.count <= 5 { return sorted }
        let rest = sorted.dropFirst(4).reduce(Decimal(0)) { $0 + $1.amount }
        return Array(sorted.prefix(4)) + [AllocationItem(title: "其他", amount: rest)]
    }
}

private struct AllocationPanel: View {
    let holdings: [Holding]
    @State private var breakdown: Breakdown = .type

    var body: some View {
        let items = breakdown.items(holdings)
        let total = items.reduce(Decimal(0)) { $0 + $1.amount }
        BoardPanel {
            HStack {
                Text("资产分布").font(.headline)
                Spacer()
                Picker("按类别查看", selection: $breakdown) {
                    ForEach(Breakdown.allCases, id: \.self) { item in
                        Text(item.rawValue).tag(item)
                    }
                }
                .labelsHidden().pickerStyle(.segmented).frame(width: 110)
            }
            if items.isEmpty {
                Text("尚无可计算占比的持仓").foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, minHeight: 132)
            } else {
                HStack(spacing: 20) {
                    Chart(items.indices, id: \.self) { index in
                        let amount = NSDecimalNumber(decimal: items[index].amount).doubleValue
                        SectorMark(angle: .value("市值", amount), innerRadius: .ratio(0.72),
                                   angularInset: items.count > 1 ? 1.3 : 0)
                            .cornerRadius(3)
                            .foregroundStyle(BoardStyle.palette[index])
                            .accessibilityLabel(items[index].title)
                    }
                    .chartLegend(.hidden)
                    .frame(minWidth: 96, idealWidth: 128, maxWidth: 148, minHeight: 125, maxHeight: 136)
                    VStack(spacing: 10) {
                        ForEach(items.indices, id: \.self) { index in
                            let item = items[index]
                            let fraction = NSDecimalNumber(decimal: item.amount / total).doubleValue
                            HStack(spacing: 8) {
                                Circle().fill(BoardStyle.palette[index]).frame(width: 8, height: 8)
                                Text(item.title).lineLimit(1)
                                Spacer(minLength: 4)
                                Text(BoardStyle.percent(fraction)).monospacedDigit().fontWeight(.medium)
                            }
                            .help("¥" + BoardStyle.number(item.amount))
                        }
                    }.frame(minWidth: 140, maxWidth: .infinity)
                }.frame(height: 132)
            }
        }
    }
}

private struct LargestHoldings: View {
    let holdings: [Holding]
    let total: Decimal

    var body: some View {
        let rows = holdings.filter { ($0.valueCNY ?? 0) > 0 }
            .sorted { ($0.valueCNY ?? 0) > ($1.valueCNY ?? 0) }.prefix(4)
        BoardPanel {
            HStack {
                Text("主要持仓").font(.headline)
                Spacer()
                Text("按账户列示 · CNY").font(.caption).foregroundStyle(.secondary)
            }.frame(height: 21)
            VStack(alignment: .leading, spacing: 11) {
                if rows.isEmpty {
                    Text("尚无可估值的持仓").foregroundStyle(.secondary).frame(maxWidth: .infinity)
                }
                ForEach(rows) { row in
                    HStack(spacing: 10) {
                        Text(row.name.isEmpty ? row.symbol : row.name)
                            .lineLimit(1).help("\(row.account) · \(row.symbol)")
                        Spacer(minLength: 3)
                        Text(BoardStyle.number(row.valueCNY)).monospacedDigit()
                        if total > 0, let value = row.valueCNY {
                            Text(BoardStyle.percent(NSDecimalNumber(decimal: value / total).doubleValue))
                                .foregroundStyle(.secondary).monospacedDigit()
                                .frame(width: 54, alignment: .trailing)
                        }
                    }
                }
            }.frame(height: 132)
        }
    }
}

struct OverviewView: View {
    let snapshot: PortfolioSnapshot
    let inspect: (WarningTarget) -> Void

    var body: some View {
        let valued = snapshot.holdings.filter { $0.valueCNY != nil }
        let total = valued.compactMap(\.valueCNY).reduce(Decimal(0), +)
        let pnl = valued.compactMap(\.pnlCNY).reduce(Decimal(0), +)
        let stale = valued.filter(\.stale).count
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                HStack(alignment: .lastTextBaseline, spacing: 32) {
                    BoardMetric(title: "持仓市值 · CNY",
                                value: BoardStyle.number(valued.isEmpty ? nil : total), prominent: true)
                    BoardMetric(title: "未实现盈亏 · CNY", value: BoardStyle.signed(valued.isEmpty ? nil : pnl),
                                color: BoardStyle.tone(pnl))
                    Spacer(minLength: 0)
                    VStack(alignment: .trailing, spacing: 6) {
                        Text("已估值 \(valued.count) / \(snapshot.holdings.count) 笔持仓")
                            .fontWeight(.medium)
                        if stale > 0 {
                            Text("\(stale) 笔使用旧行情").foregroundStyle(.orange)
                        }
                        Text("同步于 " + BoardStyle.time(snapshot.asOf)).font(.caption).foregroundStyle(.secondary)
                    }
                    .fixedSize(horizontal: true, vertical: true)
                }.padding(.horizontal, 4).padding(.vertical, 4)
                SnapshotWarnings(snapshot: snapshot, inspect: inspect)
                HistoryPanel(points: snapshot.performance, compact: true)
                HStack(alignment: .top, spacing: 16) {
                    AllocationPanel(holdings: valued)
                    LargestHoldings(holdings: valued, total: total)
                }
                if valued.count < snapshot.holdings.count {
                    Text("市值、盈亏和占比仅涵盖有价格及折算汇率的持仓。")
                        .font(.callout).foregroundStyle(.secondary)
                }
            }.padding(22)
        }
    }
}

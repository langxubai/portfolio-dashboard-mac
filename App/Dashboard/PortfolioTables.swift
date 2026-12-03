import SwiftUI

private struct AccountPicker: View {
    let accounts: [LedgerAccount]
    @Binding var account: String?

    var body: some View {
        let options = accounts.sorted { ($0.name, $0.currency, $0.id) < ($1.name, $1.currency, $1.id) }
        Picker("账户", selection: $account) {
            Text("全部账户").tag(String?.none)
            ForEach(options) { item in
                Text(item.name + " · " + item.currency).tag(Optional(item.id))
            }
        }
        .labelsHidden().frame(maxWidth: 180)
        .onChange(of: options.map(\.id), initial: true) {
            if let account, !options.contains(where: { $0.id == account }) { self.account = nil }
        }
    }
}

private struct InstrumentLabel: View {
    let name: String
    let symbol: String
    var body: some View {
        VStack(alignment: .leading, spacing: 1) {
            Text(name.isEmpty ? symbol : name).fontWeight(.medium)
            if name != symbol && !name.isEmpty {
                Text(symbol).font(.caption).foregroundStyle(.secondary)
            }
        }
        .lineLimit(1)
        .help(name + " · " + symbol)
        .padding(.vertical, 4)
    }
}

private func matches(_ query: String, symbol: String, name: String) -> Bool {
    let search = query.trimmingCharacters(in: .whitespacesAndNewlines)
    return search.isEmpty || symbol.localizedCaseInsensitiveContains(search)
        || name.localizedCaseInsensitiveContains(search)
}

private enum Order: String, CaseIterable {
    case value = "市值优先", pnl = "盈亏优先", symbol = "代码排序"

    func comesBefore(_ a: Holding, _ b: Holding) -> Bool {
        if self != .symbol {
            let left = self == .value ? a.valueCNY : a.pnlCNY
            let right = self == .value ? b.valueCNY : b.pnlCNY
            if let left, let right, left != right { return left > right }
            if (left == nil) != (right == nil) { return left != nil }
        }
        return (a.symbol, a.account, a.id) < (b.symbol, b.account, b.id)
    }
}

private func availability(_ holding: Holding) -> String {
    if holding.price == nil { return "缺价" }
    if holding.fxToCNY == nil { return "缺汇率" }
    if holding.stale { return "旧行情" }
    return holding.quoteDate == nil ? "日期未知" : "已估值"
}

struct HoldingsView: View {
    let snapshot: PortfolioSnapshot
    @State private var account: String?
    @State private var query = ""
    @State private var selection: Holding.ID?
    @State private var order: Order = .value

    private var rows: [Holding] {
        snapshot.holdings.filter {
            (account == nil || account == $0.accountID) && matches(query, symbol: $0.symbol, name: $0.name)
        }.sorted(by: order.comesBefore)
    }

    var body: some View {
        let holdings = rows
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 12) {
                AccountPicker(accounts: snapshot.accounts, account: $account)
                Picker("持仓排序", selection: $order) {
                    ForEach(Order.allCases, id: \.self) { order in Text(order.rawValue).tag(order) }
                }
                .labelsHidden().frame(width: 114)
                Spacer()
                BoardSearch(query: $query)
            }
            .padding(.horizontal, 18).padding(.vertical, 14)
            Divider()
            Table(holdings, selection: $selection) {
                TableColumn("资产") { item in
                    InstrumentLabel(name: item.name, symbol: item.symbol)
                }.width(min: 110, ideal: 165)
                TableColumn("账户") { Text($0.account).lineLimit(1).help($0.account) }
                    .width(min: 72, ideal: 112)
                TableColumn("数量") { item in
                    Text(BoardStyle.number(item.quantity, minDigits: 0, maxDigits: 8)).monospacedDigit()
                }.width(min: 64, ideal: 94)
                TableColumn("现价 · 原币") { item in
                    Text(BoardStyle.number(item.price, maxDigits: 6) + " " + item.currency)
                        .monospacedDigit()
                }.width(min: 94, ideal: 121)
                TableColumn("市值 · CNY") { item in
                    Text(BoardStyle.number(item.valueCNY)).monospacedDigit().fontWeight(.medium)
                }.width(min: 90, ideal: 116)
                TableColumn("浮盈亏 · CNY") { item in
                    Text(BoardStyle.signed(item.pnlCNY)).monospacedDigit().foregroundStyle(BoardStyle.tone(item.pnlCNY))
                }.width(min: 90, ideal: 118)
                TableColumn("估值") { item in
                    Text(availability(item)).foregroundStyle(item.valueCNY == nil || item.stale ? Color.orange : .secondary)
                }.width(min: 58, ideal: 72)
            }
            .overlay {
                if holdings.isEmpty {
                    ContentUnavailableView("没有符合条件的持仓", systemImage: "tray")
                }
            }
            Divider()
            if let item = holdings.first(where: { $0.id == selection }) {
                VStack(alignment: .leading, spacing: 7) {
                    Text("\(item.name) · \(BoardStyle.assetName(item.assetType)) · \(item.account)").fontWeight(.medium)
                    HStack(spacing: 22) {
                        Text("均价  \(BoardStyle.number(item.averageCost, maxDigits: 8)) \(item.currency)")
                        Text("折算汇率  \(BoardStyle.number(item.fxToCNY, maxDigits: 7))")
                        Text("来源  \(item.source ?? "未记录")")
                        Text("行情日期  \(item.quoteDate.map { BoardStyle.date($0) } ?? "未知")")
                    }.font(.callout).foregroundStyle(.secondary)
                }
                .textSelection(.enabled).padding(.horizontal, 18).padding(.vertical, 12)
            } else {
                let values = holdings.compactMap(\.valueCNY)
                HStack {
                    Text("已估值 \(values.count) / \(holdings.count) 笔")
                    if !values.isEmpty {
                        Text("合计 ¥" + BoardStyle.number(values.reduce(0, +))).monospacedDigit()
                    }
                    Spacer()
                    Text("选择一行查看成本与行情来源").foregroundStyle(.secondary)
                }
                .padding(.horizontal, 18).padding(.vertical, 12)
            }
        }
    }
}

private enum TradeKind: String, CaseIterable {
    case all = "", buy = "BUY", sell = "SELL", dividend = "DIVIDEND"

    var title: String {
        switch self {
        case .all: "全部类型"
        case .buy: "买入"
        case .sell: "卖出"
        case .dividend: "分红"
        }
    }
}

struct RecordsView: View {
    let snapshot: PortfolioSnapshot
    @State private var account: String?
    @State private var query = ""
    @State private var kind: TradeKind = .all
    @State private var newestFirst = true

    private var rows: [LedgerEntry] {
        snapshot.records.filter {
            (account == nil || account == $0.accountID)
                && (kind == .all || kind.rawValue == $0.tradeType)
                && matches(query, symbol: $0.symbol, name: $0.name)
        }.sorted { newestFirst ? $0.date > $1.date : $0.date < $1.date }
    }

    var body: some View {
        let records = rows
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                AccountPicker(accounts: snapshot.accounts, account: $account)
                Picker("交易类型", selection: $kind) {
                    ForEach(TradeKind.allCases, id: \.self) { kind in Text(kind.title).tag(kind) }
                }.labelsHidden().frame(width: 100)
                Button {
                    newestFirst.toggle()
                } label: {
                    Label(newestFirst ? "最新在前" : "最早在前",
                          systemImage: newestFirst ? "arrow.down" : "arrow.up")
                }
                Spacer()
                BoardSearch(query: $query)
            }
            .padding(.horizontal, 18).padding(.vertical, 14)
            Divider()
            Table(records) {
                TableColumn("时间 · 本地") { item in
                    Text(BoardStyle.time(item.date)).monospacedDigit()
                }.width(min: 136, ideal: 165)
                TableColumn("资产") { item in
                    InstrumentLabel(name: item.name, symbol: item.symbol)
                }.width(min: 110, ideal: 165)
                TableColumn("账户") { Text($0.account).lineLimit(1).help($0.account) }
                    .width(min: 75, ideal: 110)
                TableColumn("类型") { item in
                    Text(TradeKind(rawValue: item.tradeType)?.title ?? item.tradeType)
                }.width(min: 53, ideal: 58)
                TableColumn("数量") { item in
                    Text(BoardStyle.number(item.quantity, minDigits: 0, maxDigits: 8)).monospacedDigit()
                }.width(min: 75, ideal: 105)
                TableColumn("单价 · 原币") { item in
                    Text(BoardStyle.number(item.price, maxDigits: 8) + " " + item.currency).monospacedDigit()
                }.width(min: 112, ideal: 138)
                TableColumn("金额 · 原币") { item in
                    Text(BoardStyle.number(item.price * item.quantity, maxDigits: 4)).monospacedDigit()
                }.width(min: 85, ideal: 110)
            }
            .overlay {
                if records.isEmpty {
                    ContentUnavailableView("没有符合条件的交易", systemImage: "tray")
                }
            }
            Divider()
            Text("共 \(records.count) 笔交易").foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 18).padding(.vertical, 12)
        }
    }
}

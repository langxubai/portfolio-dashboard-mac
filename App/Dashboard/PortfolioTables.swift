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

private struct QuoteTimeCell: View {
    let item: Holding

    var body: some View {
        let time = HoldingQuoteTime(item)
        ViewThatFits(in: .horizontal) {
            if let clock = time.clock {
                Text(time.day + " " + clock).fixedSize()
                VStack(alignment: .leading, spacing: 1) {
                    Text(time.day)
                    Text(clock).font(.caption)
                }
            } else {
                Text(time.day)
            }
        }
        .monospacedDigit().lineLimit(1)
        .foregroundStyle(item.stale || item.price == nil || item.quoteDate == nil ? Color.orange : .secondary)
        .help(time.detail + (item.source.map { "\n" + $0 } ?? "") + (item.stale && item.price != nil ? "\n行情可能已过期" : ""))
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("行情时间 " + time.detail)
    }
}

struct HoldingsView: View {
    let snapshot: PortfolioSnapshot
    @State private var account: String?
    @State private var query = ""
    @State private var selection: Holding.ID?
    @State private var order: Order = .value

    init(snapshot: PortfolioSnapshot, target: WarningTarget?) {
        self.snapshot = snapshot
        _query = State(initialValue: target?.symbol ?? "")
        _account = State(initialValue: target?.accountID)
    }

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
                    if item.price != nil && item.fxToCNY == nil {
                        Text("缺汇率").foregroundStyle(.orange)
                    } else {
                        Text(BoardStyle.number(item.valueCNY)).monospacedDigit().fontWeight(.medium)
                    }
                }.width(min: 90, ideal: 116)
                TableColumn("浮盈亏 · CNY") { item in
                    Text(BoardStyle.signed(item.pnlCNY)).monospacedDigit().foregroundStyle(BoardStyle.tone(item.pnlCNY))
                }.width(min: 90, ideal: 118)
                TableColumn("行情时间") { item in
                    QuoteTimeCell(item: item)
                }.width(min: 92, ideal: 138)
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
                        Text("行情时间  \(HoldingQuoteTime(item).detail)")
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

struct RecordsView: View {
    @EnvironmentObject private var store: BoardStore
    let snapshot: PortfolioSnapshot
    @State private var account: String?
    @State private var query = ""
    @State private var kind: TradeKind?
    @State private var newestFirst = true
    @State private var selection = Set<String>()
    @State private var editing: LedgerEntry?
    @State private var preview: LedgerDeletion?
    @State private var deletionError: String?

    init(snapshot: PortfolioSnapshot, target: WarningTarget?) {
        self.snapshot = snapshot
        _query = State(initialValue: target?.symbol ?? "")
        _account = State(initialValue: target?.accountID)
    }

    private func review(_ ids: Set<String>) {
        guard store.canEdit, store.isLocal || store.demo, !ids.isEmpty else { return }
        do {
            preview = try snapshot.deletion(recordIDs: ids)
        } catch {
            deletionError = error.localizedDescription
        }
    }

    private var rows: [LedgerEntry] {
        snapshot.records.filter {
            (account == nil || account == $0.accountID)
                && (kind == nil || kind?.rawValue == $0.tradeType)
                && matches(query, symbol: $0.symbol, name: $0.name)
        }.sorted { newestFirst ? $0.date > $1.date : $0.date < $1.date }
    }

    var body: some View {
        let records = rows
        let localActions = store.isLocal || store.demo
        let visibleIDs = Set(records.map(\.id))
        let selected = selection.intersection(visibleIDs)
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                AccountPicker(accounts: snapshot.accounts, account: $account)
                Picker("交易类型", selection: $kind) {
                    Text("全部类型").tag(TradeKind?.none)
                    ForEach(TradeKind.allCases, id: \.self) { type in Text(type.title).tag(Optional(type)) }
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
            Table(records, selection: $selection) {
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
                }.width(min: 64, ideal: 76)
                TableColumn("数量") { item in
                    Text(BoardStyle.number(item.quantity, minDigits: 0, maxDigits: 8)).monospacedDigit()
                }.width(min: 75, ideal: 105)
                TableColumn("单价 · 原币") { item in
                    Text(item.tradeType == TradeKind.shareDividend.rawValue ? "—" :
                         BoardStyle.number(item.price, maxDigits: 8) + " " + item.currency).monospacedDigit()
                }.width(min: 112, ideal: 138)
                TableColumn("金额 · 原币") { item in
                    let amount = item.tradeType == TradeKind.shareDividend.rawValue ? "—" :
                        BoardStyle.number(item.price * item.quantity, maxDigits: 12)
                    Text(amount).monospacedDigit().help(amount)
                }.width(min: 85, ideal: 110)
                TableColumn("操作") { item in
                    if localActions {
                        HStack(spacing: 12) {
                            Button("编辑…") { editing = item }
                                .accessibilityLabel("编辑交易 \(item.symbol) \(BoardStyle.time(item.date))")
                            Button("删除…", role: .destructive) { review([item.id]) }
                                .accessibilityLabel("删除交易 \(item.symbol) \(BoardStyle.time(item.date))")
                        }
                        .buttonStyle(.link).disabled(!store.canEdit)
                    } else {
                        Text("只读").foregroundStyle(.secondary)
                    }
                }.width(min: 104, ideal: 112)
            }
            .onChange(of: visibleIDs) { selection.formIntersection(visibleIDs) }
            .onChange(of: store.sourceRevision) { selection.removeAll(); editing = nil; preview = nil; deletionError = nil }
            .overlay {
                if records.isEmpty {
                    ContentUnavailableView("没有符合条件的交易", systemImage: "tray")
                }
            }
            Divider()
            HStack(spacing: 14) {
                Text("共 \(records.count) 笔交易").monospacedDigit()
                if localActions {
                    Text("按住 ⌘ 可多选，删除前会请你确认。")
                        .font(.callout).foregroundStyle(.secondary)
                    Spacer()
                    if selected.count == 1, let row = records.first(where: { selected.contains($0.id) }),
                       let cycle = snapshot.closedTrades(containing: row),
                       cycle.records.allSatisfy({ visibleIDs.contains($0.id) }) {
                        Button("选中本轮 \(cycle.records.count) 笔") {
                            selection = Set(cycle.records.map(\.id))
                        }
                        .help("选中同一账户和资产从建仓到清仓的份额变动，保留现金分红")
                    }
                    Button(selected.isEmpty ? "删除所选…" : "删除所选 \(selected.count) 笔…", role: .destructive) {
                        review(selected)
                    }.disabled(!store.canEdit || selected.isEmpty)
                } else {
                    Spacer()
                    Text("编辑和删除交易仅在本地账本和示例账本中可用。").foregroundStyle(.secondary)
                }
            }.padding(.horizontal, 18).padding(.vertical, 11)
        }
        .sheet(item: $editing) { entry in
            TransactionSheet(snapshot: snapshot, editing: entry).environmentObject(store)
        }
        .sheet(item: $preview) { plan in
            LedgerDeletionSheet(plan: plan) { selection.removeAll() }
        }
        .alert("无法核对所选交易", isPresented: Binding(
            get: { deletionError != nil }, set: { if !$0 { deletionError = nil } }
        )) {
            Button("好", role: .cancel) {}
        } message: {
            Text(deletionError ?? "")
        }
    }
}

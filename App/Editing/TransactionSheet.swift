import SwiftUI

struct TransactionSheet: View {
    @Environment(\.dismiss) private var dismiss
    @EnvironmentObject private var store: BoardStore
    let initial: PortfolioSnapshot
    private let original: LedgerEntry?

    init(snapshot: PortfolioSnapshot, editing entry: LedgerEntry? = nil) {
        initial = snapshot
        original = entry
        guard let entry else { return }
        _tradeID = State(initialValue: entry.id)
        _accountID = State(initialValue: entry.accountID)
        _assetID = State(initialValue: entry.assetID)
        _kind = State(initialValue: TradeKind(rawValue: entry.tradeType) ?? .buy)
        _day = State(initialValue: entry.date)
        _time = State(initialValue: TradeInput.timeText(entry.date, zone: TimeZone(identifier: "Asia/Shanghai") ?? .gmt))
        let showPrice = entry.price != 0 || entry.tradeType == TradeKind.buy.rawValue
        _price = State(initialValue: showPrice ? NSDecimalNumber(decimal: entry.price).stringValue : "")
        _quantity = State(initialValue: NSDecimalNumber(decimal: entry.quantity).stringValue)
        _amount = State(initialValue: entry.price == 0 ? "" : NSDecimalNumber(decimal: entry.price * entry.quantity).stringValue)
    }

    private var snapshot: PortfolioSnapshot { store.snapshot ?? initial }
    private struct AssetRequest: Identifiable {
        let id = UUID()
        let query: String
    }
    @State private var adding: AssetRequest?

    @State private var tradeID = UUID().uuidString.lowercased()
    @State private var accountID = ""
    @State private var assetID = ""
    @State private var kind: TradeKind = .buy
    @State private var day = Date()
    @State private var time = ""
    @State private var zoneID = "Asia/Shanghai"
    @State private var basis = TradeInput.Basis.priceQuantity
    @State private var price = ""
    @State private var quantity = ""
    @State private var amount = ""
    @State private var saving = false
    @State private var errorText: String?
    private struct Review {
        let change: LedgerChange
        let detail: String
    }
    @State private var confirmation: Review?

    private let zones = ["Asia/Shanghai", "Asia/Hong_Kong", "America/New_York", "America/Chicago",
                         "America/Los_Angeles", "Europe/London", "Europe/Paris", "UTC"]
    private var zone: TimeZone { TimeZone(identifier: zoneID) ?? .gmt }
    private var account: LedgerAccount? { snapshot.accounts.first { $0.id == accountID } }
    private var asset: LedgerAsset? { snapshot.assets.first { $0.id == assetID } }
    private var availableKinds: [TradeKind] {
        TradeKind.allCases.filter { precision == .local || !$0.localOnly }
    }
    private var ready: Bool { !snapshot.accounts.isEmpty }
    private var valuesFilled: Bool {
        if kind.isQuantityOnly { return !quantity.isEmpty }
        return (basis == .quantityAmount || !price.isEmpty) && (basis == .priceAmount || !quantity.isEmpty)
            && (basis == .priceQuantity || !amount.isEmpty)
    }

    private var precision: TradePrecision { store.demo || store.isLocal ? .local : .shared }

    private func values() throws -> TradeInput {
        try TradeInput(basis: basis, price: price, quantity: quantity, amount: amount,
                       precision: precision, kind: kind)
    }

    private func closingNote(_ units: Decimal, at stamp: Date) -> String? {
        guard original == nil, kind == .sell else { return nil }
        let sale = snapshot.saleAvailability(accountID: accountID, assetID: assetID, at: stamp)
        guard sale.closesWithRemainder(units) else { return nil }
        return "卖出后尾差 \(formatted(sale.balance - units)) 份，持仓按 0 计算，成交数量和金额保留。"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack {
                Text(original == nil ? "记一笔交易" : "编辑交易").font(.title2.bold())
                Spacer()
                LedgerDestination(demo: store.demo, local: store.isLocal)
            }
            if ready {
                selections
                Divider()
                fields
                summary
            } else {
                Text("请先在“账户管理”中新增账户，再录入交易。")
                    .foregroundStyle(.secondary).padding(.vertical, 18)
            }
            if store.needsReload {
                Text("资产已写入，读回失败。请关闭此窗口并按 ⌘R 刷新，勿重复添加。")
                    .foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
            }
            if let errorText {
                Label(errorText, systemImage: "exclamationmark.triangle")
                    .foregroundStyle(.red).fixedSize(horizontal: false, vertical: true)
            }
            HStack {
                if saving { ProgressView().controlSize(.small) }
                Spacer()
                Button(ready ? "取消" : "关闭") { dismiss() }.keyboardShortcut(.cancelAction)
                if ready {
                    Button(original != nil ? "核对修改…" : (store.demo ? "保存交易" : "核对交易…")) { review() }
                        .keyboardShortcut(.defaultAction).buttonStyle(.borderedProminent)
                        .disabled(!store.canEdit || !valuesFilled || account == nil || asset == nil)
                }
            }
        }
        .padding(24).frame(width: precision == .local ? 648 : 568)
        .disabled(saving).interactiveDismissDisabled(saving)
        .onAppear {
            guard original == nil else { return }
            if time.isEmpty { setNow() }
            if snapshot.accounts.count == 1 { accountID = snapshot.accounts[0].id }
            if snapshot.assets.count == 1 { assetID = snapshot.assets[0].id }
        }
        .sheet(item: $adding) { request in
            AssetEditor(initialQuery: request.query) { item in
                assetID = item.id
                errorText = nil
            }.environmentObject(store)
        }
        .alert(original == nil ? "写入" + store.sourceName + "？" : "确认修改这笔交易？",
               isPresented: Binding(get: { confirmation != nil }, set: { if !$0 { confirmation = nil } }),
               presenting: confirmation) { review in
            Button("取消", role: .cancel) {}
            Button(original == nil ? "确认记账" : "确认修改") { save(review.change) }
        } message: { review in
            Text(review.detail)
        }
    }

    private var selections: some View {
        Grid(alignment: .leading, horizontalSpacing: 15, verticalSpacing: 13) {
            GridRow {
                Text("交易类型")
                Picker("交易类型", selection: $kind) {
                    ForEach(availableKinds, id: \.self) { type in Text(type.title).tag(type) }
                }.pickerStyle(.segmented).labelsHidden()
                    .onChange(of: kind) { old, new in
                        errorText = nil
                        if original != nil {
                            // Keep the original numeric fields available for a type correction.
                            if new.isQuantityOnly {
                                if basis == .priceAmount,
                                   let input = try? TradeInput(basis: basis, price: price, quantity: quantity,
                                                               amount: amount, precision: precision, kind: old) {
                                    quantity = NSDecimalNumber(decimal: input.quantity).stringValue
                                }
                                basis = .priceQuantity
                            } else if old.isQuantityOnly, new == .buy, price.isEmpty, original?.price == 0 {
                                price = "0"
                            }
                        } else if old.localOnly || new.localOnly || old == .dividend || new == .dividend {
                            price = ""
                            amount = ""
                            quantity = ""
                            basis = .priceQuantity
                        }
                    }
            }
            GridRow {
                Text("账户")
                Picker("账户", selection: $accountID) {
                    Text("请选择账户").tag("")
                    ForEach(snapshot.accounts.sorted { $0.name < $1.name }) { item in
                        Text(accountLabel(item)).tag(item.id)
                    }
                }.labelsHidden()
            }
            GridRow {
                Text("资产")
                HStack(spacing: 8) {
                    if !snapshot.assets.isEmpty {
                        AssetPicker(assets: snapshot.assets, selection: $assetID) { query in
                            adding = AssetRequest(query: query)
                        }
                    }
                    Button { adding = AssetRequest(query: "") } label: {
                        Label("添加资产", systemImage: "plus")
                    }.help("联网搜索名称或代码，也可手动添加").disabled(!store.canEdit)
                }
            }
            GridRow {
                Text("交易时区")
                Picker("交易时区", selection: $zoneID) {
                    ForEach(zones, id: \.self) { Text($0).tag($0) }
                }.labelsHidden()
                    .onChange(of: zoneID) { old, _ in
                        guard let priorZone = TimeZone(identifier: old),
                              let instant = try? TradeInput.instant(day: day, time: time, zone: priorZone, preserving: original?.date) else { return }
                        day = instant
                        time = TradeInput.timeText(instant, zone: zone)
                    }
            }
            GridRow {
                Text(kind.localOnly ? "到账时间" : "交易时间")
                HStack {
                    DatePicker("交易日期", selection: $day, displayedComponents: .date)
                        .labelsHidden().environment(\.timeZone, zone)
                    TextField("HH:mm:ss", text: $time)
                        .textFieldStyle(.roundedBorder).monospacedDigit()
                        .accessibilityLabel(kind.localOnly ? "到账时间" : "交易时间")
                        .help("支持 15:14、15:14:30、1514 和 151430")
                    Button("现在") { setNow() }
                }
            }
        }
    }

    private var fields: some View {
        VStack(alignment: .leading, spacing: 10) {
            if kind.isQuantityOnly {
                numberField(kind == .gift ? "获赠份额" : "实际新增份额", $quantity)
                Text(kind == .gift
                     ? "用于开户奖励等免费赠股，只填到账份额。卖出或分红时按持仓比例分摊，获赠部分只计金额，自购部分正常计算已实现收益率。"
                     : "用于公司按原有持仓派发的送股。自购和零成本份额按原比例增加，总成本不变。券商赠股请选择「免费获赠」。")
                    .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            } else {
                Picker("填写方式", selection: $basis) {
                    ForEach(TradeInput.Basis.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                }.pickerStyle(.segmented)
                    .onChange(of: basis) { old, _ in
                        // Derive the newly visible field from the latest edit, not
                        // the original amount that was prefilled when opening.
                        guard original != nil, !kind.isQuantityOnly,
                              let input = try? TradeInput(basis: old, price: price, quantity: quantity,
                                                         amount: amount, precision: precision, kind: kind)
                        else { return }
                        switch old {
                        case .priceQuantity: amount = NSDecimalNumber(decimal: input.amount).stringValue
                        case .quantityAmount: price = NSDecimalNumber(decimal: input.price).stringValue
                        case .priceAmount: quantity = NSDecimalNumber(decimal: input.quantity).stringValue
                        }
                    }
                HStack(spacing: 14) {
                    if basis != .quantityAmount { numberField(kind == .dividend ? "每份分红" : "单价", $price) }
                    if basis != .priceAmount { numberField(kind == .dividend ? "参与分红的份额" : "数量", $quantity) }
                    if basis != .priceQuantity { numberField("总额", $amount) }
                }
            }
            if kind == .buy, precision == .local, basis == .priceQuantity {
                Text("单价填 0 的份额只计盈亏金额。付费买入的份额仍计算已实现收益率。已确认是赠股时可选「免费获赠」。")
                    .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            if original?.tradeType == TradeKind.dividend.rawValue && kind.localOnly {
                Text("原数量可能是参与分红的持仓。请核实这里填的是实际新增份额。")
                    .font(.callout).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
            }
            if kind == .reinvest {
                Text("先按再投前的持仓比例分摊红利，再把全部新增份额和成本计入自购部分。请勿重复登记买入。")
                    .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            if original == nil, kind == .sell, account != nil, asset != nil,
               let stamp = try? TradeInput.instant(day: day, time: time, zone: zone) {
                let limit = snapshot.availableToSell(accountID: accountID, assetID: assetID, at: stamp)
                HStack {
                    Text("考虑后续流水，最多可卖 " + formatted(limit))
                    if limit > 0 {
                        Button("全部卖出") {
                            if basis == .priceAmount { basis = .priceQuantity }
                            quantity = NSDecimalNumber(decimal: limit).stringValue
                        }
                            .buttonStyle(.link)
                    }
                }.font(.callout).foregroundStyle(.secondary)
            }
            if kind == .dividend {
                Text("现金分红只记入流水，不改变持仓数量。").font(.callout).foregroundStyle(.secondary)
            }
        }
    }

    private func numberField(_ label: String, _ text: Binding<String>) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(label).foregroundStyle(.secondary)
            TextField("0.00", text: text).textFieldStyle(.roundedBorder)
                .monospacedDigit().accessibilityLabel(label)
        }
    }

    private var summary: some View {
        VStack(alignment: .leading, spacing: 5) {
            if let input = try? values() {
                Text(equation(input.price, input.quantity)).font(.headline).monospacedDigit()
                    .lineLimit(2).textSelection(.enabled)
                if let entered = input.enteredAmount, entered != input.amount {
                    Text("已将\(basis == .priceAmount ? "数量" : "单价")四舍五入至 \(basis == .priceAmount ? precision.quantityDigits : 4) 位小数，请核对实际入账总额。")
                        .foregroundStyle(.orange).font(.callout)
                }
                if original == nil, kind == .sell, let stamp = try? TradeInput.instant(day: day, time: time, zone: zone),
                   let note = closingNote(input.quantity, at: stamp) {
                    Text(note).font(.callout).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
                }
            } else {
                Text(kind.isQuantityOnly ? "请输入大于零的到账份额，最多 8 位小数。" : precision.guidance)
                    .foregroundStyle(.secondary)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading).padding(12)
        .background(BoardStyle.emerald.opacity(0.08), in: RoundedRectangle(cornerRadius: 9))
    }

    private func formatted(_ value: Decimal) -> String {
        BoardStyle.number(value, minDigits: 0, maxDigits: precision.amountDigits)
    }

    private func equation(_ price: Decimal, _ quantity: Decimal) -> String {
        if kind == .gift { return "获赠 \(formatted(quantity)) 份 · 支付金额 0" }
        if kind == .shareDividend { return "新增 \(formatted(quantity)) 份 · 总成本不变" }
        return formatted(price) + " × " + formatted(quantity) + " = " + formatted(price * quantity)
            + " " + (asset?.currency ?? "")
    }

    private func accountLabel(_ item: LedgerAccount) -> String {
        let duplicate = snapshot.accounts.contains { $0.id != item.id && $0.name == item.name && $0.currency == item.currency }
        return item.name + " · " + item.currency + (duplicate ? " · " + item.id.prefix(8) : "")
    }

    private func timestamp(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = zone
        formatter.dateFormat = "yyyy-MM-dd HH:mm:ss"
        return formatter.string(from: date)
    }

    private func setNow() {
        day = Date()
        time = TradeInput.timeText(day, zone: zone)
    }

    private func review() {
        guard !saving else { return }
        errorText = nil
        do {
            let value = try values()
            let date = try TradeInput.instant(day: day, time: time, zone: zone, preserving: original?.date)
            let trade = NewTrade(id: tradeID, accountID: accountID, assetID: assetID, tradeType: kind.rawValue,
                                 tradeTime: date, quantity: value.quantity, price: value.price)
            if let original {
                let change = LedgerChange.updateTrade(before: original, after: trade)
                try change.validate(in: snapshot, precision: precision)
                saving = true
                Task {
                    defer { saving = false }
                    do {
                        let issues = try await store.previewTradeEdit(before: original, after: trade)
                        confirmation = Review(change: change, detail: editSummary(original, trade, issues))
                    } catch { errorText = error.localizedDescription }
                }
                return
            }
            let change = LedgerChange.record(trade)
            try change.validate(in: snapshot, precision: precision)
            if store.demo { save(change); return }
            let detail = (account?.name ?? "") + " · " + kind.title + " " + (asset?.symbol ?? "")
                + "\n" + equation(trade.price, trade.quantity)
                + (closingNote(trade.quantity, at: trade.tradeTime).map { "\n" + $0 } ?? "")
                + "\n" + timestamp(trade.tradeTime) + " " + zoneID
                + (store.isLocal ? "\n只在此 Mac 记账，不向券商下单。" : "\n仅记录交易，其他客户端同步后可见。")
            confirmation = Review(change: change, detail: detail)
        } catch { errorText = error.localizedDescription }
    }

    private func editSummary(_ before: LedgerEntry, _ after: NewTrade, _ issues: [LedgerWarning]) -> String {
        let previousKind = TradeKind(rawValue: before.tradeType)
        let previousNumbers = previousKind?.isQuantityOnly == true
            ? "新增 \(formatted(before.quantity)) 份"
            : "\(formatted(before.price)) × \(formatted(before.quantity)) = \(formatted(before.price * before.quantity)) \(before.currency)"
        let oldAccount = snapshot.accounts.first { $0.id == before.accountID }.map(accountLabel) ?? before.account
        var sections = [
            "修改前 · \(oldAccount) · \(before.symbol) · \(previousKind?.title ?? before.tradeType)\n\(previousNumbers)\n\(timestamp(before.date)) \(zoneID)",
            "修改后 · \(account.map(accountLabel) ?? "") · \(asset?.symbol ?? "") · \(kind.title)\n\(equation(after.price, after.quantity))\n\(timestamp(after.tradeTime)) \(zoneID)"
        ]
        if let issue = issues.first {
            let symbol = snapshot.assets.first { $0.id == issue.assetID }?.symbol ?? ""
            let owner = snapshot.accounts.first { $0.id == issue.accountID }?.name ?? ""
            sections.append("修改后相关持仓有 \(issues.count) 笔超卖。\(owner) · \(symbol)\n\(issue.detail)（本地时间）\n可先保存，再到资产总览核对。")
        }
        sections.append(store.demo ? "修改仅对本次示例有效。" : "只更新本机原记录，保存后重算持仓与收益。")
        return sections.joined(separator: "\n\n")
    }

    private func save(_ change: LedgerChange) {
        guard !saving else { return }
        saving = true
        Task {
            defer { saving = false }
            do {
                try await store.save(change)
                dismiss()
            } catch { errorText = error.localizedDescription }
        }
    }
}

private struct AssetPicker: View {
    let assets: [LedgerAsset]
    @Binding var selection: String
    let add: (String) -> Void
    @State private var open = false
    @State private var query = ""
    @FocusState private var focused: Bool

    private var filtered: [LedgerAsset] {
        let term = query.trimmingCharacters(in: .whitespacesAndNewlines)
        return assets.filter { term.isEmpty || $0.symbol.localizedCaseInsensitiveContains(term)
            || $0.name.localizedCaseInsensitiveContains(term) }.sorted { $0.symbol < $1.symbol }
    }

    private func label(_ item: LedgerAsset) -> String {
        item.symbol + " · " + item.name + " · " + item.currency
    }

    var body: some View {
        Button {
            query = ""
            open = true
        } label: {
            HStack {
                Text(assets.first { $0.id == selection }.map(label) ?? "选择资产或搜索代码").lineLimit(1)
                Spacer()
                Image(systemName: "chevron.up.chevron.down").font(.caption)
            }.contentShape(Rectangle())
        }
        .popover(isPresented: $open) {
            VStack(spacing: 10) {
                TextField("搜索账本里的名称或代码", text: $query)
                    .textFieldStyle(.roundedBorder).focused($focused)
                    .onSubmit { if let item = filtered.first { choose(item) } }
                List(filtered) { item in
                    Button {
                        choose(item)
                    } label: {
                        HStack {
                            Text(label(item)).lineLimit(1)
                            Spacer()
                            if item.id == selection { Image(systemName: "checkmark") }
                        }.contentShape(Rectangle()).padding(.vertical, 3)
                    }.buttonStyle(.plain)
                }
                .listStyle(.plain)
                .overlay { if filtered.isEmpty { Text("账本里没有匹配的资产").foregroundStyle(.secondary) } }
                Divider()
                Button {
                    let term = query.trimmingCharacters(in: .whitespacesAndNewlines)
                    open = false
                    add(term)
                } label: {
                    Label("联网搜索并添加资产…", systemImage: "globe")
                }.help("只把上方搜索词发送给行情服务")
            }
            .padding(12).frame(width: 388, height: 262)
            .onAppear { focused = true }
        }
    }

    private func choose(_ item: LedgerAsset) {
        selection = item.id
        open = false
    }
}

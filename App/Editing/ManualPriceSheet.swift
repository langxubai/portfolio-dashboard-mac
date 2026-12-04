import SwiftUI

struct ManualPriceSheet: View {
    @EnvironmentObject private var store: BoardStore
    @Environment(\.dismiss) private var dismiss

    let asset: LedgerAsset
    @State private var day = Date()
    @State private var input = ""
    @State private var rows: [ManualPriceEntry] = []
    @State private var editing: ManualPriceEntry?
    @State private var confirmation: ManualPriceChange?
    @State private var message: String?
    @State private var issue: String?
    @State private var loading = true
    @State private var loaded = false
    @State private var saving = false
    @FocusState private var focusPrice: Bool

    private var canWrite: Bool {
        store.isLocal && asset.assetType == "Custom" && store.canEdit && loaded && !loading && !saving
    }

    private var existing: ManualPriceEntry? {
        let key = ManualPriceDay.key(day)
        return editing ?? rows.first { $0.day == key }
    }

    private func priceText(_ price: Decimal) -> String {
        BoardStyle.number(price, minDigits: 0, maxDigits: 4) + " " + asset.currency
    }

    private func stamp(_ item: ManualPriceEntry) -> String {
        let c = ManualPriceDay.calendar.dateComponents([.hour, .minute, .second], from: item.recordedAt)
        return item.day + String(format: " %02d:%02d:%02d", c.hour!, c.minute!, c.second!)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Text("手动录价").font(.title2.bold())
                Spacer()
                Label("本地账本", systemImage: "internaldrive").foregroundStyle(.secondary)
            }
            Text("\(asset.name) · \(asset.symbol) · \(asset.currency)").font(.headline).textSelection(.enabled)
            Text("填写每份资产的价格。自定义资产只使用手动记录，补录过去的日期会重算历史估值。")
                .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            entryForm
            if let issue {
                Label(issue, systemImage: "exclamationmark.triangle").foregroundStyle(.orange)
                    .font(.callout).fixedSize(horizontal: false, vertical: true)
            } else if let message {
                Label(message, systemImage: "checkmark.circle").foregroundStyle(BoardStyle.emerald).font(.callout)
            }
            Divider()
            HStack {
                Text("价格记录 · \(rows.count)").font(.headline)
                Spacer()
                if loading || saving { ProgressView().controlSize(.small) }
                Button("刷新记录") { Task { await refresh() } }
                    .buttonStyle(.link).disabled(loading || saving)
            }
            history
            HStack {
                Text("日期按上海时间。同日有多笔时，采用最后一笔有效价格。")
                    .font(.caption).foregroundStyle(.secondary)
                Spacer()
                Button("完成") { dismiss() }.keyboardShortcut(.cancelAction).disabled(saving)
            }
        }
        .frame(width: 566).padding(24)
        .interactiveDismissDisabled(saving)
        .task {
            await refresh()
            focusPrice = loaded
        }
        .alert(confirmTitle, isPresented: Binding(get: { confirmation != nil },
                                                 set: { if !$0 { confirmation = nil } }),
               presenting: confirmation) { change in
            Button("取消", role: .cancel) {}
            if case .remove = change.action {
                Button("确认删除", role: .destructive) { submit(change) }
            } else {
                Button("确认更正") { submit(change) }
            }
        } message: { change in
            Text(confirmText(change))
        }
    }

    private var entryForm: some View {
        let matched = existing
        let amount = ManualPriceChange.amount(input)
        return VStack(alignment: .leading, spacing: 9) {
            HStack(spacing: 10) {
                DatePicker("日期", selection: $day, in: ...Date(), displayedComponents: .date)
                    .environment(\.calendar, ManualPriceDay.calendar)
                    .environment(\.timeZone, ManualPriceDay.calendar.timeZone)
                    .environment(\.locale, Locale(identifier: "zh_CN"))
                    .fixedSize().disabled(editing != nil)
                TextField("单位价格", text: $input).textFieldStyle(.roundedBorder)
                    .focused($focusPrice).accessibilityLabel("单位价格")
                Text(asset.currency).foregroundStyle(.secondary)
                Button(matched == nil ? "保存价格" : "更正价格…") {
                    if let matched {
                        confirmation = ManualPriceChange(asset: asset, action: .correct(matched, price: input))
                    } else {
                        submit(ManualPriceChange(asset: asset, action: .add(day: day, price: input)))
                    }
                }
                .buttonStyle(.borderedProminent).keyboardShortcut(.defaultAction)
                .disabled(amount == nil || amount == matched?.price || (matched?.recordedAt ?? .distantPast) > .now)
            }
            HStack {
                if !input.isEmpty && amount == nil {
                    Text("请输入非负数，最多 14 位整数和 4 位小数。").foregroundStyle(.orange)
                } else if let matched {
                    if matched.recordedAt > .now {
                        Text("已有未来时间的记录，请先核对该笔价格。").foregroundStyle(.orange)
                    } else {
                        Text("将更正 \(stamp(matched)) 的 \(priceText(matched.price))。").foregroundStyle(.secondary)
                    }
                } else {
                    Text("选择今天或过去的日期，可填写零价。").foregroundStyle(.secondary)
                }
                Spacer()
                if editing != nil {
                    Button("取消更正") { clearEntry() }.buttonStyle(.link)
                }
            }.font(.callout)
        }
        .disabled(!canWrite)
    }

    private var history: some View {
        let current = rows.first { $0.recordedAt <= .now && $0.price >= 0 }
        return ScrollView {
            LazyVStack(spacing: 0) {
                ForEach(rows) { item in
                    HStack(spacing: 12) {
                        Text(stamp(item)).monospacedDigit()
                        if item.id == current?.id {
                            Text("当前").foregroundStyle(BoardStyle.emerald).font(.caption)
                        } else if item.recordedAt > .now || item.price < 0 {
                            Text("未采用").foregroundStyle(.orange).font(.caption)
                        }
                        Spacer()
                        Text(priceText(item.price)).monospacedDigit().textSelection(.enabled)
                        Button("更正") {
                            editing = item
                            day = item.recordedAt
                            input = NSDecimalNumber(decimal: item.price).stringValue
                            issue = nil
                            message = nil
                            focusPrice = true
                        }.buttonStyle(.link).disabled(item.recordedAt > .now)
                        Button(role: .destructive) {
                            confirmation = ManualPriceChange(asset: asset, action: .remove(item))
                        } label: { Image(systemName: "trash") }
                        .buttonStyle(.borderless)
                        .accessibilityLabel("删除 \(stamp(item)) 的价格")
                    }
                    .disabled(!canWrite).padding(.horizontal, 10).padding(.vertical, 8)
                    Divider()
                }
            }
        }
        .frame(height: 200)
        .background(.quaternary.opacity(0.35), in: RoundedRectangle(cornerRadius: 8))
        .overlay {
            if loaded && !loading && rows.isEmpty {
                Text("暂无价格记录，请在上方填写首笔价格。").foregroundStyle(.secondary)
            }
        }
    }

    private var confirmTitle: String {
        if case .remove = confirmation?.action { return "删除这笔价格？" }
        return "更正这笔价格？"
    }

    private func confirmText(_ change: ManualPriceChange) -> String {
        switch change.action {
        case .remove(let entry):
            return "\(asset.symbol) · \(stamp(entry)) · \(priceText(entry.price))\n将重新计算持仓和历史估值。删除后无法撤销。"
        case .correct(let entry, let price):
            return "\(asset.symbol) · \(stamp(entry))\n\(priceText(entry.price)) → \(price) \(asset.currency)\n只修改这笔记录的单位价格，保留原时间。"
        case .add: return ""
        }
    }

    private func clearEntry() {
        input = ""
        editing = nil
        day = .now
        message = nil
        issue = nil
    }

    private func refresh() async {
        guard store.isLocal, asset.assetType == "Custom" else {
            loading = false
            issue = "请在本地账本选择自定义资产。"
            return
        }
        loading = true
        defer { loading = false }
        do {
            let selected = asset
            rows = try await Task.detached { try LocalDatabase().manualPrices(for: selected) }.value
            loaded = true
            clearEntry()
        } catch {
            loaded = false
            issue = error.localizedDescription
        }
    }

    private func submit(_ change: ManualPriceChange) {
        guard canWrite else { return }
        issue = nil
        message = nil
        saving = true
        Task {
            defer { saving = false }
            do {
                try await store.saveManualPrice(change)
                await refresh()
                guard loaded else {
                    issue = "改动已保存，暂时无法读取价格记录。请刷新后核对。"
                    return
                }
                switch change.action {
                case .add: message = "价格已保存。"
                case .correct: message = "已更正这笔价格。"
                case .remove: message = "已删除这笔价格。"
                }
                focusPrice = true
            } catch { issue = error.localizedDescription }
        }
    }
}

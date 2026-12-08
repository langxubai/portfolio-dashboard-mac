import SwiftUI

struct LedgerDeletionSheet: View {
    @EnvironmentObject private var store: BoardStore
    @Environment(\.dismiss) private var dismiss

    let plan: LedgerDeletion
    let onDeleted: () -> Void
    @State private var confirmedHistory = false
    @State private var removing = false
    @State private var issue: String?

    private var includesHistory: Bool { plan.account != nil && !plan.records.isEmpty }
    private var canRemove: Bool {
        (store.isLocal || store.demo) && store.canEdit && !removing && issue == nil
            && (!includesHistory || confirmedHistory)
    }

    private var actionTitle: String {
        if includesHistory { return "删除账户和 \(plan.records.count) 笔交易" }
        if plan.account != nil { return "删除空账户" }
        return "删除 \(plan.records.count) 笔交易"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Text(plan.account == nil ? "确认删除交易" : "确认删除账户").font(.title2.bold())
                Spacer()
                Label(store.sourceName, systemImage: store.demo ? "book.closed" : "internaldrive")
                    .foregroundStyle(.secondary)
            }
            if let account = plan.account {
                Text("\(account.name) · \(account.currency)").font(.headline)
                    .lineLimit(2).help(account.name + "\n" + account.id)
                Label("已核对该账户的全部资产，当前持仓为零。", systemImage: "checkmark.circle")
                    .foregroundStyle(BoardStyle.emerald)
            } else {
                Label("已核对所选交易涉及的账户和资产，删除前后持仓均为零。", systemImage: "checkmark.circle")
                    .foregroundStyle(BoardStyle.emerald)
            }
            if plan.records.isEmpty {
                Text("此账户没有交易记录。").foregroundStyle(.secondary)
            } else {
                if plan.usedShareTolerance {
                    Text("核对时已将不足 0.000001 份的卖出尾差按零计算。请确认实际持仓已清零。")
                        .font(.callout).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
                }
                Text(includesHistory ? "同时删除该账户的全部 \(plan.records.count) 笔交易" :
                        "仅删除以下 \(plan.records.count) 笔交易，保留账户")
                    .font(.headline)
                ScrollView {
                    LazyVStack(spacing: 0) {
                        ForEach(plan.records) { entry in
                            row(entry)
                            Divider()
                        }
                    }
                }
                .frame(height: CGFloat(min(plan.records.count, 3)) * 68)
                .background(.quaternary.opacity(0.35), in: RoundedRectangle(cornerRadius: 8))
            }
            Text((store.demo ? "示例改动仅本次有效。" : "删除后无法撤销。")
                 + (plan.records.isEmpty ? "" : "应用将重算历史收益曲线。")
                 + "此操作只更改账本，不会向券商下单。")
                .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            if includesHistory {
                Toggle("我确认同时删除该账户的全部 \(plan.records.count) 笔交易", isOn: $confirmedHistory)
                    .toggleStyle(.checkbox).disabled(removing)
            }
            if let issue {
                Label(issue, systemImage: "exclamationmark.triangle")
                    .foregroundStyle(.orange).font(.callout).fixedSize(horizontal: false, vertical: true)
            }
            Divider()
            HStack {
                if removing { ProgressView().controlSize(.small) }
                Spacer()
                Button(issue == nil ? "取消" : "关闭") { dismiss() }
                    .keyboardShortcut(.defaultAction).disabled(removing)
                Button(actionTitle, role: .destructive) { remove() }.disabled(!canRemove)
            }
        }
        .frame(width: 620).padding(22)
        .interactiveDismissDisabled(removing)
        .onExitCommand { if !removing { dismiss() } }
    }

    private func row(_ entry: LedgerEntry) -> some View {
        let direction = switch entry.tradeType {
        case "BUY": "买入"
        case "SELL": "卖出"
        case "DIVIDEND": "分红"
        default: entry.tradeType
        }
        return VStack(alignment: .leading, spacing: 5) {
            HStack {
                Text(direction).fontWeight(.medium)
                Text(entry.symbol).fontWeight(.semibold).lineLimit(1).help(entry.symbol + " · " + entry.name)
                Text(entry.account).lineLimit(1).help(entry.account)
                Spacer()
                Text(BoardStyle.time(entry.date)).fixedSize()
            }
            Text("数量 \(NSDecimalNumber(decimal: entry.quantity).stringValue)  ·  单价 \(NSDecimalNumber(decimal: entry.price).stringValue) \(entry.currency)")
                .font(.callout).foregroundStyle(.secondary)
        }
        .monospacedDigit().padding(.horizontal, 12).padding(.vertical, 10)
    }

    private func remove() {
        guard canRemove else { return }
        removing = true
        Task {
            defer { removing = false }
            do {
                try await store.delete(plan)
                onDeleted()
                dismiss()
            } catch { issue = error.localizedDescription }
        }
    }
}

import SwiftUI

struct AccountsView: View {
    @EnvironmentObject private var store: BoardStore
    let snapshot: PortfolioSnapshot

    @State private var query = ""
    private struct Editor: Identifiable {
        let id = UUID()
        let original: LedgerAccount?
    }
    @State private var editor: Editor?
    @State private var deletion: LedgerAccount?
    @State private var preview: LedgerDeletion?
    @State private var errorText: String?
    @State private var removing = false

    private var accounts: [LedgerAccount] {
        let term = query.trimmingCharacters(in: .whitespacesAndNewlines)
        return snapshot.accounts.filter {
            term.isEmpty || $0.name.localizedCaseInsensitiveContains(term)
                || $0.currency.localizedCaseInsensitiveContains(term)
        }.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    var body: some View {
        let localActions = store.isLocal || store.demo
        let positions = Dictionary(grouping: snapshot.holdings.filter { $0.quantity != 0 }, by: \.accountID)
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 12) {
                Text("共 \(snapshot.accounts.count) 个账户").font(.headline)
                Spacer()
                TextField("搜索名称或币种", text: $query)
                    .textFieldStyle(.roundedBorder)
                    .frame(maxWidth: 212)
                Button {
                    editor = Editor(original: nil)
                } label: {
                    Label("新增账户", systemImage: "plus")
                }
                .buttonStyle(.borderedProminent)
                .disabled(!store.canEdit || removing)
            }
            .padding(.horizontal, 18).padding(.vertical, 14)
            Divider()
            Table(accounts) {
                TableColumn("账户名称") { account in
                    Label(account.name, systemImage: "wallet.pass")
                        .lineLimit(1).help(account.name + "\n" + account.id)
                        .padding(.vertical, 7)
                }.width(min: 155, ideal: 275)
                TableColumn("账户币种") { account in
                    Text(account.currency).monospaced()
                }.width(min: 80, ideal: 110)
                TableColumn("交易记录") { account in
                    Text("\(account.transactionCount) 笔").monospacedDigit()
                }.width(min: 80, ideal: 110)
                TableColumn("当前持仓") { account in
                    let count = positions[account.id]?.count ?? 0
                    Text(count > 0 ? "持有 \(count) 项" : "无持仓")
                        .foregroundStyle(count > 0 ? Color.primary : Color.secondary)
                }.width(min: 75, ideal: 98)
                TableColumn("操作") { account in
                    HStack(spacing: 14) {
                        Button("编辑") { editor = Editor(original: account) }
                        Button("删除…", role: .destructive) {
                            if localActions {
                                do { preview = try snapshot.deletion(accountID: account.id) }
                                catch { errorText = error.localizedDescription }
                            } else {
                                deletion = account
                            }
                        }
                        .disabled(positions[account.id] != nil || (!localActions && account.transactionCount > 0))
                        .help(positions[account.id] != nil ? "尚有持仓，无法删除" :
                              localActions ? "核对账户和将删除的交易记录" : "共享账本仅可删除空账户")
                        .accessibilityLabel("删除账户 \(account.name)")
                    }
                    .buttonStyle(.link)
                    .disabled(!store.canEdit || removing)
                }.width(min: 100, ideal: 130)
            }
            .overlay {
                if accounts.isEmpty {
                    if snapshot.accounts.isEmpty {
                        ContentUnavailableView("还没有账户", systemImage: "wallet.pass",
                                               description: Text("点击右上角的“新增账户”，添加第一个账户。"))
                    } else {
                        ContentUnavailableView.search(text: query)
                    }
                }
            }
            Divider()
            Label(localActions ? "仅可删除无持仓的账户。有历史交易时，需核对并确认一并删除全部流水。"
                  : "共享账本仅可删除没有交易记录的空账户。",
                  systemImage: "lock")
                .foregroundStyle(.secondary).font(.callout)
                .padding(.horizontal, 18).padding(.vertical, 11)
        }
        .sheet(item: $editor) { item in
            AccountEditor(snapshot: snapshot, original: item.original, id: item.id)
        }
        .sheet(item: $preview) { plan in
            LedgerDeletionSheet(plan: plan) {}
        }
        .onChange(of: store.sourceRevision) { preview = nil; deletion = nil; errorText = nil }
        .alert("删除空账户？", isPresented: Binding(get: { deletion != nil }, set: { if !$0 { deletion = nil } }),
               presenting: deletion) { item in
            Button("取消", role: .cancel) {}
            Button("确认删除", role: .destructive) { remove(item) }
        } message: { item in
            Text("将从共享账本中删除“\(item.name)”（\(item.currency)）。删除后无法撤销，其他客户端也会同步此变更。")
        }
        .alert("账户未能删除", isPresented: Binding(get: { errorText != nil }, set: { if !$0 { errorText = nil } })) {
            Button("好", role: .cancel) {}
        } message: { Text(errorText ?? "") }
    }

    private func remove(_ account: LedgerAccount) {
        guard !removing else { return }
        removing = true
        Task {
            defer { removing = false }
            do {
                let change = LedgerChange.deleteAccount(account)
                try change.validate(in: snapshot)
                try await store.save(change)
            } catch { errorText = error.localizedDescription }
        }
    }
}

struct LedgerDestination: View {
    let demo: Bool
    let local: Bool
    var body: some View {
        Label(demo ? "示例账本 · 本次有效" : local ? "本地账本 · 仅存于此 Mac" : "共享账本 · 其他客户端可见",
              systemImage: demo ? "book.closed" : "externaldrive.connected.to.line.below")
            .font(.callout).foregroundStyle(.secondary)
    }
}

private struct AccountEditor: View {
    @Environment(\.dismiss) private var dismiss
    @EnvironmentObject private var store: BoardStore
    let snapshot: PortfolioSnapshot
    let original: LedgerAccount?
    @State private var draft: LedgerAccount
    @State private var saving = false
    @State private var errorText: String?
    @FocusState private var focusName: Bool

    init(snapshot: PortfolioSnapshot, original: LedgerAccount?, id: UUID) {
        self.snapshot = snapshot
        self.original = original
        _draft = State(initialValue: original ?? LedgerAccount(id: id.uuidString.lowercased(), name: "", currency: "CNY"))
    }

    private var normalized: LedgerAccount {
        var account = draft
        account.name = account.name.trimmingCharacters(in: .whitespacesAndNewlines)
        account.currency = account.currency.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        return account
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            HStack {
                Text(original == nil ? "新增账户" : "编辑账户").font(.title2.bold())
                Spacer()
                LedgerDestination(demo: store.demo, local: store.isLocal)
            }
            Grid(alignment: .leading, horizontalSpacing: 14, verticalSpacing: 12) {
                GridRow {
                    Text("账户名称")
                    TextField("例如 华泰证券", text: $draft.name).focused($focusName)
                }
                GridRow {
                    Text("账户币种")
                    HStack {
                        TextField("三位币种代码", text: $draft.currency)
                        Menu("常用币种") {
                            ForEach(["CNY", "USD", "HKD", "EUR", "JPY", "GBP", "SGD"], id: \.self) { code in
                                Button(code) { draft.currency = code }
                            }
                        }.fixedSize()
                    }
                }
            }.textFieldStyle(.roundedBorder)
            Text("账户币种仅作标记，历史交易按资产币种计算。")
                .font(.callout).foregroundStyle(.secondary)
            if let errorText {
                Label(errorText, systemImage: "exclamationmark.triangle").foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
            }
            HStack {
                if saving { ProgressView().controlSize(.small) }
                Spacer()
                Button("取消") { dismiss() }.keyboardShortcut(.cancelAction)
                Button(store.demo ? "保存" : "保存到" + store.sourceName) { save() }
                    .keyboardShortcut(.defaultAction).buttonStyle(.borderedProminent)
                    .disabled(normalized.name.isEmpty || normalized.currency.isEmpty || normalized == original || !store.canEdit)
            }
        }
        .padding(24).frame(width: 474)
        .disabled(saving).interactiveDismissDisabled(saving)
        .onAppear { focusName = true }
        .onChange(of: draft) { errorText = nil }
    }

    private func save() {
        guard !saving else { return }
        let change: LedgerChange = original.map { .updateAccount(before: $0, after: normalized) }
            ?? .createAccount(normalized)
        saving = true
        Task {
            defer { saving = false }
            do {
                try change.validate(in: snapshot)
                try await store.save(change)
                dismiss()
            } catch { errorText = error.localizedDescription }
        }
    }
}

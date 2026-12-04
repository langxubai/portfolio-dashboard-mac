import SwiftUI

/// Only a deliberate online lookup may supply a nonempty initialQuery.
/// Typing in the asset catalogue or changing the fields below never sends a request.
struct AssetEditor: View {
    @EnvironmentObject private var store: BoardStore
    @Environment(\.dismiss) private var dismiss
    let onChoose: (LedgerAsset) -> Void

    private struct Lookup: Identifiable {
        let id = UUID()
        let term: String
    }

    @State private var query: String
    @State private var lookup: Lookup?
    @State private var matches: [AssetMatch] = []
    @State private var lookupNote: String?
    @State private var editing = false
    @State private var source = ""
    @State private var symbol = ""
    @State private var name = ""
    @State private var assetType = "Stock"
    @State private var currency = "USD"
    @State private var assetID = UUID().uuidString.lowercased()
    @State private var saving = false
    @State private var saveError: String?
    @FocusState private var focus: Field?
    private enum Field { case search, symbol }

    init(initialQuery: String, onChoose: @escaping (LedgerAsset) -> Void) {
        let term = initialQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        _query = State(initialValue: term)
        _lookup = State(initialValue: term.isEmpty ? nil : Lookup(term: term))
        self.onChoose = onChoose
    }

    private var draft: LedgerAsset {
        LedgerAsset(id: assetID, symbol: LedgerAsset.canonicalSymbol(symbol),
                    name: name.trimmingCharacters(in: .whitespacesAndNewlines), assetType: assetType,
                    currency: currency.trimmingCharacters(in: .whitespacesAndNewlines).uppercased())
    }

    private func existing(_ code: String) -> LedgerAsset? {
        let key = LedgerAsset.canonicalSymbol(code)
        guard !key.isEmpty else { return nil }
        return store.snapshot?.assets.first { LedgerAsset.canonicalSymbol($0.symbol) == key }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 15) {
            HStack {
                Text(editing ? "核对资产信息" : "添加资产").font(.title2.bold())
                Spacer()
                LedgerDestination(demo: store.demo, local: store.isLocal)
            }
            if editing {
                details
            } else {
                search
            }
            Divider()
            HStack {
                if editing {
                    Button("返回搜索") { editing = false; focus = .search }
                } else {
                    Button("手动填写") { prepare(nil) }
                }
                Spacer()
                if saving { ProgressView().controlSize(.small) }
                Button("取消") { dismiss() }.keyboardShortcut(.cancelAction)
                if editing {
                    let item = existing(symbol)
                    Button(item != nil ? "使用已有资产" : (store.demo ? "添加资产" : "添加到" + store.sourceName)) {
                        if let item { choose(item) } else { save() }
                    }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
                    .disabled(!store.canEdit || (item == nil && (draft.name.isEmpty || draft.symbol.isEmpty || draft.currency.isEmpty)))
                }
            }
        }
        .frame(width: 558).padding(23)
        .disabled(saving).interactiveDismissDisabled(saving)
        .onAppear { focus = .search }
        .task(id: lookup?.id) {
            guard let request = lookup else { return }
            do {
                let result = try await AssetSearch.search(request.term)
                guard !Task.isCancelled, lookup?.id == request.id else { return }
                matches = result
                lookupNote = result.isEmpty ? "没有找到匹配项。试试完整代码，或手动填写。" : nil
            } catch {
                guard !Task.isCancelled, lookup?.id == request.id else { return }
                lookupNote = error.localizedDescription
            }
            lookup = nil
        }
    }

    private var search: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                TextField("输入名称或代码，如 腾讯控股、AAPL、510300", text: $query)
                    .textFieldStyle(.roundedBorder).focused($focus, equals: .search)
                    .accessibilityLabel("资产名称或代码")
                    .onSubmit { startSearch() }
                    .onChange(of: query) {
                        lookup = nil
                        matches = []
                        lookupNote = nil
                    }
                Button("联网搜索") { startSearch() }
                    .buttonStyle(.borderedProminent)
                    .disabled(lookup != nil || query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
            Text("按回车或点“联网搜索”只会向公开行情服务发送搜索词。")
                .font(.callout).foregroundStyle(.secondary)
            Group {
                if lookup != nil {
                    ProgressView("正在查找资产…").controlSize(.small)
                } else if !matches.isEmpty {
                    ScrollView {
                        LazyVStack(spacing: 0) {
                            ForEach(matches) { match in
                                resultRow(match)
                                Divider()
                            }
                        }
                    }
                } else {
                    VStack(spacing: 10) {
                        Image(systemName: lookupNote == nil ? "magnifyingglass" : "magnifyingglass.circle")
                            .font(.largeTitle).foregroundStyle(.secondary)
                        Text(lookupNote ?? "选择匹配结果后，自动填入名称、代码、类型和币种。")
                            .multilineTextAlignment(.center).foregroundStyle(.secondary)
                    }.padding(20)
                }
            }
            .frame(maxWidth: .infinity).frame(height: 230)
            .background(.quaternary.opacity(0.35), in: RoundedRectangle(cornerRadius: 10))
        }
    }

    private func resultRow(_ match: AssetMatch) -> some View {
        Button {
            prepare(match)
        } label: {
            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 4) {
                    Text(match.name).lineLimit(1).fontWeight(.medium)
                    Text([match.symbol, match.market, BoardStyle.assetName(match.assetType), match.currency]
                        .filter { !$0.isEmpty }.joined(separator: " · "))
                        .foregroundStyle(.secondary).font(.callout).lineLimit(1)
                }
                Spacer()
                if existing(match.symbol) != nil {
                    Text("已添加").foregroundStyle(BoardStyle.emerald).font(.callout)
                }
                Text(match.source).foregroundStyle(.secondary).font(.callout)
                Image(systemName: "chevron.right").foregroundStyle(.tertiary)
            }
            .padding(.horizontal, 13).padding(.vertical, 9)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain).help(match.name + " · " + match.symbol)
    }

    private var details: some View {
        VStack(alignment: .leading, spacing: 13) {
            if !source.isEmpty {
                Label("来自\(source)，请核对市场、代码和币种。", systemImage: "globe")
                    .foregroundStyle(.secondary).font(.callout)
            }
            Grid(alignment: .leading, horizontalSpacing: 14, verticalSpacing: 12) {
                GridRow {
                    Text("资产代码")
                    TextField("如 AAPL、0700.HK、510300.SS", text: $symbol)
                        .focused($focus, equals: .symbol)
                        .accessibilityLabel("资产代码")
                }
                GridRow {
                    Text("资产名称")
                    TextField("资产显示名称", text: $name).accessibilityLabel("资产名称")
                }
                GridRow {
                    Text("资产类型")
                    Picker("资产类型", selection: $assetType) {
                        ForEach(LedgerAsset.supportedTypes, id: \.self) { type in
                            Text(BoardStyle.assetName(type)).tag(type)
                        }
                    }
                    .labelsHidden().onChange(of: assetType) {
                        if assetType == "FundCN" { currency = "CNY" }
                    }
                }
                GridRow {
                    Text("计价币种")
                    HStack {
                        TextField("三位币种代码", text: $currency).accessibilityLabel("计价币种")
                        Menu("常用币种") {
                            ForEach(["CNY", "USD", "HKD", "EUR", "JPY", "GBP", "SGD"], id: \.self) { code in
                                Button(code) { currency = code }
                            }
                        }.fixedSize()
                    }
                }
            }.textFieldStyle(.roundedBorder)
            guidance
                .font(.callout).fixedSize(horizontal: false, vertical: true)
                .padding(12).frame(maxWidth: .infinity, alignment: .leading)
                .background(BoardStyle.emerald.opacity(0.08), in: RoundedRectangle(cornerRadius: 9))
            if let saveError {
                Label(saveError, systemImage: "exclamationmark.triangle")
                    .foregroundStyle(.red).fixedSize(horizontal: false, vertical: true)
            }
        }.onChange(of: draft) { saveError = nil }
    }

    @ViewBuilder private var guidance: some View {
        if let item = existing(symbol) {
            Label("代码已在账本中。将使用“\(item.name)”（\(item.symbol) · \(item.currency)），不修改原资料。",
                  systemImage: "checkmark.circle")
        } else if draft.symbol.isEmpty || (assetType == "FundCN" && draft.symbol.range(of: "^[0-9]{6}$", options: .regularExpression) == nil) {
            Text(assetType == "FundCN" ? "场外基金请填写六位数字代码，保留开头的零。" :
                    "沪深股票和 ETF 请带 .SS 或 .SZ，港股用 .HK，加密资产如 BTC-USD。")
        } else if draft.supportsMacQuote {
            Label("\(draft.symbol) · \(draft.currency) 支持 Mac 行情查询。", systemImage: "chart.line.uptrend.xyaxis")
        } else {
            Label(assetType == "Custom" ? "自定义资产使用账本中的手工净值。" :
                    "当前代码与币种组合暂不支持 Mac 直接报价。仍可添加并使用已有账本快照。",
                  systemImage: "info.circle")
        }
    }

    private func startSearch() {
        let term = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !term.isEmpty, lookup == nil else { return }
        lookupNote = nil
        matches = []
        lookup = Lookup(term: term)
    }

    private func prepare(_ match: AssetMatch?) {
        lookup = nil
        source = [match?.source, match?.market].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " · ")
        symbol = match?.symbol ?? ""
        name = match?.name ?? ""
        assetType = match?.assetType ?? "Stock"
        currency = match?.currency ?? "USD"
        saveError = nil
        editing = true
        focus = match == nil ? .symbol : nil
    }

    private func choose(_ item: LedgerAsset) {
        onChoose(item)
        dismiss()
    }

    private func save() {
        guard !saving, let snapshot = store.snapshot else { return }
        let item = draft
        let change = LedgerChange.createAsset(item)
        do {
            try change.validate(in: snapshot)
        } catch {
            saveError = error.localizedDescription
            return
        }
        saving = true
        Task {
            defer { saving = false }
            do {
                try await store.save(change)
                if !store.needsReload, let saved = store.snapshot?.assets.first(where: { $0.id == item.id }) {
                    onChoose(saved)
                }
                dismiss()
            } catch {
                saveError = error.localizedDescription
            }
        }
    }
}

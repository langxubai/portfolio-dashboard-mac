import SwiftUI

private extension HistoryRow {
    var manual: Bool { asset.assetType == "Custom" }
    var supported: Bool { HistoryProvider.supports(asset.historyInstrument) }
    var needsManual: Bool {
        guard manual, let firstTrade else { return false }
        return start.map { $0 > firstTrade } ?? true
    }
    var needsAttention: Bool {
        if manual { return needsManual }
        return firstTrade != nil && (!supported || issue != nil || count == 0 || !ranges.isEmpty)
    }
    var state: String {
        if manual {
            if needsManual { return count == 0 ? "待录价" : "缺首日价格" }
            return count == 0 ? "手动录价" : "已录价"
        }
        if firstTrade == nil { return "暂无持有记录" }
        if !supported { return "暂不支持" }
        if issue != nil { return "需核对" }
        if !ranges.isEmpty { return "待补齐" }
        return count == 0 ? "等待发布" : "已有日价"
    }
}

struct HistoryManagementView: View {
    private enum Filter: String, CaseIterable { case all = "全部", listed = "公开行情", custom = "自定义", missing = "待处理" }
    @EnvironmentObject private var store: BoardStore
    @State private var rows = [HistoryRow]()
    @State private var query = ""
    @State private var filter = Filter.all
    @State private var manualAsset: LedgerAsset?
    @State private var error: String?
    @State private var loading = false

    init(symbol: String = "") {
        _query = State(initialValue: symbol)
    }

    private var filtered: [HistoryRow] {
        let term = query.trimmingCharacters(in: .whitespacesAndNewlines)
        return rows.filter { row in
            if !term.isEmpty && !row.asset.symbol.localizedCaseInsensitiveContains(term)
                && !row.asset.name.localizedCaseInsensitiveContains(term) { return false }
            switch filter {
            case .all: return true
            case .listed: return !row.manual
            case .custom: return row.manual
            case .missing: return row.needsAttention
            }
        }
    }

    var body: some View {
        Group {
            if store.isLocal {
                // Measure the header at the actual detail width. A narrow sizing
                // probe from NavigationSplitView can otherwise turn the wrapping
                // description into a window-height minimum for both columns.
                GeometryReader { area in
                    VStack(alignment: .leading, spacing: 0) {
                        header.padding(.horizontal, 20).padding(.vertical, 14)
                            .layoutPriority(1)
                        Divider()
                        if let error {
                            Label(error, systemImage: "exclamationmark.triangle").foregroundStyle(.orange).padding()
                        }
                        results.frame(maxWidth: .infinity, minHeight: 0, maxHeight: .infinity)
                    }
                    .frame(width: area.size.width, height: area.size.height, alignment: .topLeading)
                }
                .task(id: store.historyRevision) { await reload() }
                .onChange(of: store.snapshot?.asOf) { Task { await reload() } }
                .sheet(item: $manualAsset) { asset in
                    ManualPriceSheet(asset: asset).environmentObject(store)
                }
            } else {
                ContentUnavailableView("请打开本地账本", systemImage: "internaldrive",
                    description: Text("在左下角「账本与数据」选择本地账本，即可补齐历史行情或录入自定义资产价格。当前账本不会被修改。"))
            }
        }
    }

    @ViewBuilder private var results: some View {
        let visible = filtered
        if loading && rows.isEmpty {
            ProgressView("正在检查本地记录…")
        } else if visible.isEmpty {
            ContentUnavailableView(rows.isEmpty ? "还没有资产" : "没有匹配的资产", systemImage: "calendar",
                description: Text(rows.isEmpty ? "先在资产管理中添加资产或从账本文件导入。" : "可以切换分类或清除搜索。"))
        } else {
            ScrollView {
                LazyVStack(spacing: 0) {
                    ForEach(visible) { row in
                        entry(row)
                        Divider().padding(.leading, 20)
                    }
                }
            }
        }
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 12) {
                Toggle("自动补齐", isOn: store.automaticHistoryBinding).toggleStyle(.switch)
                Text("按首次持有日查询，含已清仓标的").foregroundStyle(.secondary).font(.callout)
                Spacer()
                if store.historyRunning {
                    Button("停止") { store.stopHistory() }
                } else {
                    Button { store.updateHistory() } label: {
                        Label("补齐缺失行情", systemImage: "arrow.triangle.2.circlepath")
                    }.buttonStyle(.borderedProminent).disabled(store.busy || rows.isEmpty)
                }
            }
            HStack {
                if store.historyRunning { ProgressView().controlSize(.small) }
                Text(store.historyProgress?.status ?? "公开标的 \(rows.filter { !$0.manual }.count) 项 · 自定义资产 \(rows.filter(\.manual).count) 项")
                Spacer()
                Text("手工价格待补 \(rows.filter(\.needsManual).count) 项")
                    .foregroundStyle(rows.contains(where: \.needsManual) ? Color.orange : Color.secondary)
            }.font(.callout).monospacedDigit()
            Text("联网查询使用公开代码、日期区间及所需币种。自定义资产沿用最近一次手工价格。首次录价前，历史图可按成本估算。")
                .font(.callout).foregroundStyle(.secondary)
            HStack {
                Picker("分类", selection: $filter) {
                    ForEach(Filter.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                }.pickerStyle(.segmented).labelsHidden().frame(width: 308)
                Spacer()
                BoardSearch(query: $query)
                Button { Task { await reload() } } label: {
                    Image(systemName: "arrow.clockwise")
                }.help("重新读取本地覆盖范围").disabled(loading)
            }
        }
    }

    private func entry(_ row: HistoryRow) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 14) {
                VStack(alignment: .leading, spacing: 4) {
                    Text(row.asset.symbol).font(.headline).lineLimit(1)
                    Text(row.asset.name).lineLimit(1).foregroundStyle(.secondary)
                }.frame(minWidth: 115, maxWidth: .infinity, alignment: .leading).help(row.asset.name)
                VStack(alignment: .leading, spacing: 4) {
                    Text(row.count == 0 ? "暂无价格记录" : "\(row.start ?? "—") 至 \(row.end ?? "—")")
                        .monospacedDigit()
                    Text("共 \(row.count) 日 · 首次持有 \(row.firstTrade ?? "—")")
                        .font(.callout).foregroundStyle(.secondary)
                }.frame(width: 222, alignment: .leading)
                VStack(alignment: .leading, spacing: 4) {
                    Text(row.state).foregroundStyle(row.needsAttention ? .orange : BoardStyle.emerald)
                    Text(row.updated.map { BoardStyle.time($0) } ?? "尚无更新时间")
                        .font(.caption).foregroundStyle(.secondary).monospacedDigit()
                        .help(row.manual ? "最近一笔手工价格的记录时间" : "最近一次成功取得历史行情的时间")
                }.frame(width: 134, alignment: .leading)
                Group {
                    if row.manual {
                        Button("手动录价") { manualAsset = row.asset }
                            .disabled(!store.canEdit).accessibilityLabel("为 \(row.asset.symbol) 手动录价")
                    } else {
                        Button(row.count == 0 ? "补齐" : "重新下载") {
                            store.updateHistory(only: row.id, force: true)
                        }.disabled(store.busy || store.historyRunning || !row.supported || row.firstTrade == nil)
                            .help("从首次持有日起重新获取该标的日价，失败时保留原记录")
                            .accessibilityLabel("下载 \(row.asset.symbol) 历史行情")
                    }
                }.frame(width: 94, alignment: .trailing)
            }
            if row.needsManual, let first = row.firstTrade {
                Text("请从 \(first) 起补录实际单位价格。").font(.caption).foregroundStyle(.orange)
            } else if let issue = row.issue {
                Text(issue).font(.caption).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
            } else if let source = row.source, !row.manual {
                Text(source).font(.caption).foregroundStyle(.secondary)
            }
        }.padding(.horizontal, 20).padding(.vertical, 12)
    }

    private func reload() async {
        guard store.isLocal else { return }
        loading = true
        defer { loading = false }
        do {
            let fresh = try await Task.detached { try LocalDatabase().historyRows(at: .now, force: false) }.value
            guard !Task.isCancelled, store.isLocal else { return }
            rows = fresh.sorted { $0.asset.symbol.localizedStandardCompare($1.asset.symbol) == .orderedAscending }
            error = nil
        } catch { self.error = error.localizedDescription }
    }
}

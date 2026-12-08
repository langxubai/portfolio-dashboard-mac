import SwiftUI

extension LedgerAsset {
    var supportsMacQuote: Bool {
        MarketQuotes.supports(MarketAsset(id: id, symbol: symbol, assetType: assetType, currency: currency))
    }
}

struct AssetsView: View {
    @EnvironmentObject private var store: BoardStore
    let snapshot: PortfolioSnapshot
    @State private var query = ""
    @State private var selection: String?
    @State private var editor: Request?
    @State private var pricing: LedgerAsset?

    private struct Request: Identifiable {
        let id = UUID()
        let query: String
    }

    private var term: String { query.trimmingCharacters(in: .whitespacesAndNewlines) }

    private var assets: [LedgerAsset] {
        let needle = term
        return snapshot.assets.filter {
            needle.isEmpty || $0.name.localizedCaseInsensitiveContains(needle)
                || $0.symbol.localizedCaseInsensitiveContains(needle)
                || LedgerAsset.canonicalSymbol($0.symbol) == LedgerAsset.canonicalSymbol(needle)
        }.sorted { $0.symbol.localizedStandardCompare($1.symbol) == .orderedAscending }
    }

    var body: some View {
        let rows = assets
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 12) {
                Text("共 \(snapshot.assets.count) 项资产").font(.headline)
                Spacer()
                BoardSearch(query: $query)
                Button {
                    editor = Request(query: term)
                } label: {
                    Label(term.isEmpty ? "添加资产" : "联网搜索", systemImage: term.isEmpty ? "plus" : "globe")
                }
                .buttonStyle(.borderedProminent)
                .disabled(!store.canEdit)
                .help(term.isEmpty ? "联网查找或手动添加资产" : "仅将搜索框中的关键词发送到公开行情服务")
            }
            .padding(.horizontal, 18).padding(.vertical, 14)
            Divider()
            Table(rows, selection: $selection) {
                TableColumn("代码") { item in
                    Text(item.symbol).monospaced().lineLimit(1).help(item.symbol)
                        .padding(.vertical, 7)
                }.width(min: 98, ideal: 138)
                TableColumn("资产名称") { item in
                    Text(item.name).lineLimit(1).help(item.name)
                }.width(min: 145, ideal: 250)
                TableColumn("类型") { item in
                    Text(BoardStyle.assetName(item.assetType))
                }.width(min: 78, ideal: 106)
                TableColumn("计价币种") { item in
                    Text(item.currency).monospaced()
                }.width(min: 78, ideal: 92)
                TableColumn("Mac 行情") { item in
                    if item.assetType == "Custom" && store.isLocal {
                        Button("手动录价…") { pricing = item }
                            .buttonStyle(.link).disabled(!store.canEdit)
                            .accessibilityLabel("为\(item.name)手动录价")
                            .help("录入单位价格，补录或更正历史净值")
                    } else {
                        Text(item.supportsMacQuote ? "支持查询" : (item.assetType == "Custom" ? "手工净值" : "仅账本快照"))
                            .foregroundStyle(item.supportsMacQuote ? BoardStyle.emerald : Color.secondary)
                    }
                }.width(min: 95, ideal: 115)
            }
            .overlay {
                if rows.isEmpty {
                    ContentUnavailableView {
                        Label(term.isEmpty ? "还没有资产" : "账本中没有匹配的资产", systemImage: "magnifyingglass")
                    } description: {
                        Text(term.isEmpty ? "点右上角“添加资产”，按名称或代码查找，也可以手动填写。"
                             : "点“联网搜索”查找新标的，或手动添加。")
                    }
                }
            }
            Divider()
            Label("这里列出全部已添加的资产。买入、份额分红或红利再投到账后，资产会出现在持仓里。", systemImage: "info.circle")
                .font(.callout).foregroundStyle(.secondary)
                .padding(.horizontal, 18).padding(.vertical, 11)
        }
        .sheet(item: $pricing) { item in
            ManualPriceSheet(asset: item)
        }
        .sheet(item: $editor) { request in
            AssetEditor(initialQuery: request.query) { item in
                query = item.symbol
                selection = item.id
            }
        }
    }
}

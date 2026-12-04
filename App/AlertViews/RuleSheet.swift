import SwiftUI

struct RuleSheet: View {
    @EnvironmentObject private var store: BoardStore
    @EnvironmentObject private var monitor: MonitorController
    @EnvironmentObject private var remote: SharedAlerts
    @Environment(\.dismiss) private var dismiss

    let onSaved: (Bool) -> Void
    @State private var shared: Bool
    @State private var id = UUID()
    @State private var choice = ""
    @State private var symbol = ""
    @State private var market = "美股"
    @State private var kind = MonitorKind.priceAbove
    @State private var target = ""
    @State private var window = 60
    @State private var cooldown = 60
    @State private var error: String?
    @State private var saving = false

    init(preferShared: Bool, onSaved: @escaping (Bool) -> Void) {
        _shared = State(initialValue: preferShared)
        self.onSaved = onSaved
    }

    private var connected: Bool {
        store.alertConnection != nil && store.alertConnection == remote.connection
    }

    private var ledgerName: String { store.isLocal ? "本地账本" : "共享账本" }
    private var independentName: String { store.isLocal ? "独立规则" : "仅本机" }

    private var assets: [LedgerAsset] {
        (store.snapshot?.assets ?? []).filter { shared || $0.supportsMacQuote }
            .sorted { $0.symbol.localizedStandardCompare($1.symbol) == .orderedAscending }
    }

    private var asset: MarketAsset {
        if let row = assets.first(where: { $0.id == choice }) {
            return .init(id: row.id, symbol: row.symbol, assetType: row.assetType, currency: row.currency)
        }
        let code = shared ? "" : LedgerAsset.canonicalSymbol(symbol)
        let currency = ["港股": "HKD", "A 股": "CNY", "场外基金": "CNY"][market] ?? "USD"
        let type = ["加密资产": "Crypto", "场外基金": "FundCN"][market] ?? "Stock"
        return .init(id: [type, code, currency].joined(separator: ":"), symbol: code, assetType: type, currency: currency)
    }

    private var rule: MonitorRule? {
        let input = target.trimmingCharacters(in: .whitespacesAndNewlines)
        let pattern = shared ? #"^[0-9]{1,14}(\.[0-9]{1,4})?$"# : #"^[0-9]{1,14}(\.[0-9]{1,8})?$"#
        guard input.range(of: pattern, options: .regularExpression) != nil,
              let value = Decimal(string: input, locale: Locale(identifier: "en_US_POSIX")),
              value > 0, !asset.symbol.isEmpty, kind != .unsupported else { return nil }
        var item = MonitorRule(id: id, asset: asset, kind: kind, threshold: value,
                               windowMinutes: window, cooldownMinutes: cooldown)
        if shared {
            guard connected, let source = remote.connection, UUID(uuidString: asset.id) != nil else { return nil }
            if source.isLocal && !item.isUsable { return nil }
            item.project = source.project
        } else if !item.isUsable { return nil }
        return item
    }

    private var thresholdLabel: String {
        if kind.isPercentage { return "幅度（%）" }
        return (kind.isWindowed ? "变动金额" : "目标价") + "（\(asset.currency)）"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("添加价格提醒").font(.title2.bold())
            if connected {
                Picker("保存位置", selection: $shared) {
                    Text(ledgerName).tag(true)
                    Text(independentName).tag(false)
                }.pickerStyle(.segmented)
            }
            Form {
                Picker("标的", selection: $choice) {
                    Text(shared ? "请选择账本中的资产" : "手动输入代码").tag("")
                    ForEach(assets) { row in
                        Text("\(row.symbol) · \(row.name) · \(row.currency)").tag(row.id)
                    }
                }
                if choice.isEmpty && !shared {
                    Picker("市场", selection: $market) {
                        ForEach(["美股", "港股", "A 股", "场外基金", "加密资产"], id: \.self) { Text($0).tag($0) }
                    }
                    TextField("标的代码", text: $symbol, prompt: Text(
                        ["美股": "AAPL", "港股": "0700.HK", "A 股": "600519.SS", "场外基金": "000001", "加密资产": "BTC-USD"][market] ?? ""))
                }
                Picker("条件", selection: $kind) {
                    ForEach(MonitorKind.allCases.filter {
                        $0 != .unsupported && (asset.assetType != "FundCN" || !$0.isWindowed)
                    }) { option in Text(option.title).tag(option) }
                }
                TextField(thresholdLabel, text: $target, prompt: Text(kind.isPercentage ? "5 表示 5%" : "大于零"))
                if kind.isWindowed {
                    Picker("时间窗口", selection: $window) {
                        ForEach([5, 15, 30, 60, 240, 1440], id: \.self) { Text("\($0) 分钟").tag($0) }
                    }
                    Picker("冷却时间", selection: $cooldown) {
                        ForEach([0, 5, 15, 60, 240, 1440], id: \.self) { Text("\($0) 分钟").tag($0) }
                    }
                }
            }
            notes
            if let error {
                Label(error, systemImage: "exclamationmark.triangle").foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
            }
            HStack {
                if saving { ProgressView().controlSize(.small) }
                Spacer()
                Button("取消") { dismiss() }.keyboardShortcut(.cancelAction)
                Button(shared ? "保存到" + ledgerName : (store.isLocal ? "保存为独立规则" : "保存到本机")) { save() }
                    .keyboardShortcut(.defaultAction)
                    .disabled(rule == nil || store.busy || (shared && remote.busy))
            }
        }
        .frame(width: 452).padding(24)
        .disabled(saving).interactiveDismissDisabled(saving)
        .onChange(of: shared) {
            error = nil
            if !assets.contains(where: { $0.id == choice }) { choice = "" }
        }
        .onChange(of: asset.assetType) {
            if asset.assetType == "FundCN", kind.isWindowed { kind = .priceAbove }
        }
    }

    private var notes: some View {
        VStack(alignment: .leading, spacing: 6) {
            if shared && assets.isEmpty {
                Text("请先在「资产管理」添加标的，再创建" + ledgerName + "提醒。").foregroundStyle(.orange)
            } else if !asset.symbol.isEmpty && !MarketQuotes.supports(asset) {
                Text(shared && !store.isLocal ? "Mac 暂不支持该标的报价，需由其他兼容客户端检查。" : "无法查询该代码，请核对市场和后缀。")
                    .foregroundStyle(.orange)
            }
            if !target.isEmpty && rule == nil && !asset.symbol.isEmpty && ((shared && !store.isLocal) || MarketQuotes.supports(asset)) {
                Text(shared ? "阈值须大于零，最多 14 位整数、4 位小数。" : "阈值须大于零，最多 14 位整数、8 位小数。")
                    .foregroundStyle(.orange)
            }
            Text(kind.isWindowed ?
                "助手会先积累价格样本。检查间隔建议短于时间窗口。" :
                "达到条件后提醒一次，可以手动重新启用。")
            if shared {
                Text(store.isLocal
                    ? "规则只写入本地账本。需要联网检查行情时，请打开后台监控并勾选「检查本地账本规则」。"
                    : "保存后立即启用，其他客户端同步可见。由 Mac 检查需打开后台监控及共享检查开关。")
            } else {
                Text(store.isLocal
                    ? "独立规则保存在这台 Mac，切换账本后仍保留。打开后台监控后会联网查询行情。"
                    : "规则保存在这台 Mac。即使使用示例标的，也会查询真实行情并保留规则。")
            }
        }
        .font(.callout).foregroundStyle(.secondary)
        .fixedSize(horizontal: false, vertical: true)
    }

    private func save() {
        guard let item = rule, !saving else { return }
        saving = true
        error = nil
        Task {
            defer { saving = false }
            if shared {
                do { try await remote.apply(.create(item)) }
                catch { self.error = error.localizedDescription; return }
            } else if !monitor.change({ $0.rules.append(item) }) {
                error = monitor.issue ?? "无法保存提醒。"
                return
            }
            onSaved(shared)
            dismiss()
        }
    }
}

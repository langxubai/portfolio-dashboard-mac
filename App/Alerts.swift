import SwiftUI
import ServiceManagement

@MainActor
final class MonitorController: ObservableObject {
    private static let bundleID = "dev.financeboard.mac.monitor"
    private let login = SMAppService.loginItem(identifier: bundleID)
    @Published private(set) var settings = MonitorStore.settings()
    @Published private(set) var status = MonitorStore.status()
    @Published private(set) var running = false
    @Published var issue: String?
    @Published var loginEnabled = false
    @Published var requiresApproval = false
    @Published var processing = false

    var stateText: String {
        guard settings.enabled else { return "后台监控已关闭" }
        return running ? "后台监控运行中" : "助手未运行"
    }

    init() {
        DistributedNotificationCenter.default().addObserver(
            self, selector: #selector(refreshState), name: MonitorStore.statusChanged, object: nil)
        let center = NSWorkspace.shared.notificationCenter
        for name in [NSWorkspace.didTerminateApplicationNotification, NSWorkspace.didLaunchApplicationNotification] {
            center.addObserver(self, selector: #selector(appChanged(_:)), name: name, object: nil)
        }
        refreshState()
    }

    @objc private func appChanged(_ note: Notification) {
        if let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
           app.bundleIdentifier == Self.bundleID { refreshState() }
    }

    @objc func refreshState() {
        settings = MonitorStore.settings()
        status = MonitorStore.status()
        running = !NSRunningApplication.runningApplications(withBundleIdentifier: Self.bundleID).isEmpty
        loginEnabled = login.status == .enabled || login.status == .requiresApproval
        requiresApproval = login.status == .requiresApproval
    }

    @discardableResult
    func change(_ modify: (inout MonitorSettings) -> Void) -> Bool {
        var next = settings
        modify(&next)
        do {
            try MonitorStore.saveSettings(next)
            settings = next
            issue = nil
            return true
        } catch {
            issue = "保存失败，请确认本机应用数据目录可写。"
            return false
        }
    }

    func setMonitoring(_ enabled: Bool) async {
        guard !processing else { return }
        processing = true
        defer { processing = false; refreshState() }
        guard change({ $0.enabled = enabled }) else { return }
        if !enabled {
            if loginEnabled { await setLogin(false) }
            return
        }
        if running { MonitorStore.checkNow(); return }
        let path = Bundle.main.bundleURL.appendingPathComponent("Contents/Library/LoginItems/FinanceBoardMonitor.app")
        do {
            let options = NSWorkspace.OpenConfiguration()
            options.activates = false
            _ = try await NSWorkspace.shared.openApplication(at: path, configuration: options)
        } catch {
            change { $0.enabled = false }
            issue = "无法打开内置提醒助手。请确认使用了完整的 FinanceBoard.app。"
        }
    }

    func setLogin(_ value: Bool) async {
        do {
            if value { try login.register() } else { try await login.unregister() }
            issue = nil
        } catch {
            issue = "系统未能修改登录项，请在系统设置的「登录项与扩展」中确认权限。"
        }
        refreshState()
    }

    func alreadyFired(_ rule: MonitorRule) -> Bool {
        !rule.kind.isPercentage && status.lastTriggered[rule.id] != nil
    }
}

struct AlertsView: View {
    @EnvironmentObject var store: BoardStore
    @EnvironmentObject var monitor: MonitorController
    @Environment(\.scenePhase) private var phase
    @State private var adding = false
    @State private var removing: MonitorRule?

    var body: some View {
        Form {
            Section {
                Toggle("在后台监控价格", isOn: Binding(get: { monitor.settings.enabled }, set: { value in
                    Task { await monitor.setMonitoring(value) }
                })).toggleStyle(.switch).disabled(monitor.processing)
                if monitor.settings.enabled {
                    Toggle("登录 Mac 时自动启动助手", isOn: Binding(get: { monitor.loginEnabled }, set: { value in
                        Task { await monitor.setLogin(value) }
                    }))
                    if monitor.requiresApproval {
                        Button("在系统设置中允许登录项") { SMAppService.openSystemSettingsLoginItems() }
                    }
                    Picker("检查间隔", selection: Binding(get: { monitor.settings.intervalMinutes }, set: { minutes in
                        monitor.change { $0.intervalMinutes = minutes }
                    })) {
                        ForEach([1, 5, 15, 30, 60], id: \.self) { Text("每 \($0) 分钟").tag($0) }
                    }
                    HStack {
                        VStack(alignment: .leading, spacing: 4) {
                            Text(monitor.stateText)
                            if let last = monitor.status.lastCheck {
                                Text("\(BoardStyle.time(last))  ·  \(monitor.status.message)")
                                    .foregroundStyle(.secondary).font(.callout)
                            }
                        }
                        Spacer()
                        if monitor.running {
                            Button("立即检查") { MonitorStore.checkNow() }
                        } else {
                            Button("启动助手") { Task { await monitor.setMonitoring(true) } }
                        }
                    }
                }
                if let issue = monitor.issue { Text(issue).foregroundStyle(.orange) }
            } footer: {
                Text("关闭主窗口后，菜单栏助手仍会检查本机规则。Mac 睡眠期间暂停，唤醒后重新取价。首次监控有效规则时请允许系统通知。")
            }
            Section {
                if monitor.settings.rules.isEmpty {
                    ContentUnavailableView {
                        Label("还没有价格提醒", systemImage: "bell.badge")
                    } description: {
                        Text("选择一个标的，为目标价或一段时间内的涨跌幅设置提醒。")
                    } actions: {
                        Button("添加提醒…") { adding = true }.buttonStyle(.borderedProminent)
                    }.padding(.vertical, 20)
                } else {
                    ForEach(monitor.settings.rules) { rule in ruleRow(rule) }
                    Button("添加提醒…", systemImage: "plus") { adding = true }
                }
            } header: {
                Text("本机规则")
            } footer: {
                Text("规则保存在这台 Mac 上，与所选账本独立。即使从示例标的添加，助手也会查询真实行情。一次性价格提醒成功提交给系统后自动完成。")
            }
        }
        .formStyle(.grouped)
        .onAppear { monitor.refreshState() }
        .onChange(of: phase) { _, value in if value == .active { monitor.refreshState() } }
        .sheet(isPresented: $adding) {
            RuleSheet(holdings: store.snapshot?.holdings ?? [])
        }
        .alert("移除这条本机提醒？", isPresented: Binding(get: { removing != nil }, set: { if !$0 { removing = nil } }),
               presenting: removing) { rule in
            Button("移除", role: .destructive) { monitor.change { $0.rules.removeAll { $0.id == rule.id } } }
            Button("取消", role: .cancel) {}
        }
    }

    func ruleRow(_ rule: MonitorRule) -> some View {
        let unit = rule.kind.isPercentage ? "%" : " " + rule.asset.currency
        let prefix = rule.kind.isPercentage ? "\(rule.windowMinutes) 分钟内" : ""
        return HStack(spacing: 14) {
            VStack(alignment: .leading, spacing: 5) {
                Text(rule.asset.symbol).font(.headline)
                Text(prefix + rule.kind.title + " " + BoardStyle.number(rule.threshold, maxDigits: 8) + unit)
                if let quote = monitor.status.quotes[rule.asset.id] {
                    Text("上次报价 \(BoardStyle.number(quote.price, maxDigits: 8)) · \(BoardStyle.time(quote.date))")
                        .font(.caption).foregroundStyle(.secondary)
                }
                if let event = monitor.status.lastTriggered[rule.id] {
                    Text("上次提醒 \(BoardStyle.time(event))").font(.caption).foregroundStyle(.secondary)
                }
            }
            Spacer()
            if monitor.alreadyFired(rule) {
                Button("重新启用") {
                    monitor.change { settings in
                        if let i = settings.rules.firstIndex(where: { $0.id == rule.id }) {
                            settings.rules[i].id = UUID()
                            settings.rules[i].enabled = true
                        }
                    }
                }
            } else {
                Toggle("启用 \(rule.asset.symbol)", isOn: Binding(get: { rule.enabled }, set: { value in
                    monitor.change { settings in
                        if let i = settings.rules.firstIndex(where: { $0.id == rule.id }) { settings.rules[i].enabled = value }
                    }
                })).labelsHidden().toggleStyle(.switch)
            }
            Button(role: .destructive) { removing = rule } label: { Image(systemName: "trash") }
                .buttonStyle(.borderless).accessibilityLabel("移除提醒")
        }.padding(.vertical, 5)
    }
}

struct RuleSheet: View {
    let holdings: [Holding]
    @EnvironmentObject var monitor: MonitorController
    @Environment(\.dismiss) private var dismiss
    @State private var choice = ""
    @State private var symbol = ""
    @State private var market = "美股"
    @State private var kind = MonitorKind.priceAbove
    @State private var target = ""
    @State private var window = 60
    @State private var cooldown = 60

    var assets: [MarketAsset] {
        Array(Set(holdings.map(\.marketAsset).filter(MarketQuotes.supports))).sorted { $0.symbol < $1.symbol }
    }

    var asset: MarketAsset {
        if let match = assets.first(where: { $0.id == choice }) { return match }
        let code = symbol.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        let currency = ["港股": "HKD", "A 股": "CNY", "场外基金": "CNY"][market] ?? "USD"
        let type = ["加密资产": "Crypto", "场外基金": "FundCN"][market] ?? "Stock"
        return MarketAsset(id: [type, code, currency].joined(separator: ":"), symbol: code, assetType: type, currency: currency)
    }

    var rule: MonitorRule? {
        guard target.range(of: #"^[0-9]{1,12}(\.[0-9]{1,8})?$"#, options: .regularExpression) != nil,
              let value = Decimal(string: target, locale: Locale(identifier: "en_US_POSIX")), value > 0 else { return nil }
        let candidate = MonitorRule(asset: asset, kind: kind, threshold: value, windowMinutes: window, cooldownMinutes: cooldown)
        return candidate.isUsable ? candidate : nil
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("添加价格提醒").font(.title2.bold())
            Form {
                Picker("标的", selection: $choice) {
                    Text("手动输入代码").tag("")
                    ForEach(assets) { item in Text("\(item.symbol) · \(item.currency)").tag(item.id) }
                }
                if choice.isEmpty {
                    Picker("市场", selection: $market) {
                        ForEach(["美股", "港股", "A 股", "场外基金", "加密资产"], id: \.self) { Text($0).tag($0) }
                    }
                    TextField("标的代码", text: $symbol, prompt: Text(["美股": "AAPL", "港股": "00700.HK", "A 股": "600519.SS", "场外基金": "000001", "加密资产": "BTC-USD"][market] ?? ""))
                }
                Picker("条件", selection: $kind) {
                    ForEach(MonitorKind.allCases.filter { asset.assetType != "FundCN" || !$0.isPercentage }) { k in
                        Text(k.title).tag(k)
                    }
                }
                TextField(kind.isPercentage ? "幅度（%）" : "目标价（\(asset.currency)）", text: $target)
                if kind.isPercentage {
                    Picker("时间窗口", selection: $window) {
                        ForEach([5, 15, 30, 60, 240, 1440], id: \.self) { Text("\($0) 分钟").tag($0) }
                    }
                    Picker("冷却时间", selection: $cooldown) {
                        ForEach([5, 15, 60, 240, 1440], id: \.self) { Text("\($0) 分钟").tag($0) }
                    }
                }
            }
            Text(kind.isPercentage ? "从启用后开始积累有效价格样本。检查间隔建议短于时间窗口。" : "达到条件后提醒一次，可以手动重新启用。")
                .font(.callout).foregroundStyle(.secondary)
            if let error = monitor.issue { Text(error).foregroundStyle(.orange) }
            HStack {
                Spacer()
                Button("取消") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("保存") {
                    if let rule, monitor.change({ $0.rules.append(rule) }) { dismiss() }
                }.keyboardShortcut(.defaultAction).disabled(rule == nil)
            }
        }.frame(width: 400).padding(24)
            .onChange(of: asset.assetType) { _, type in if type == "FundCN" { kind = .priceAbove } }
    }
}

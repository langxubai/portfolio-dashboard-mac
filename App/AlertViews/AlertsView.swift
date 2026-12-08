import SwiftUI
import ServiceManagement

struct AlertsView: View {
    @EnvironmentObject private var store: BoardStore
    @EnvironmentObject private var monitor: MonitorController
    @EnvironmentObject private var remote: SharedAlerts
    @Environment(\.scenePhase) private var phase

    private enum Tab: String, CaseIterable { case rules = "提醒规则", history = "触发历史" }
    private enum Scope { case all, ledger, independent }

    @State private var tab = Tab.rules
    @State private var scope = Scope.all
    @State private var query = ""
    @State private var selectedRule: MonitorRule?
    @State private var adding = false
    @State private var removing: MonitorRule?
    @State private var issue: String?
    @State private var expanded = false
    @State private var problemsOnly = false

    private var connected: Bool {
        store.alertConnection != nil && store.alertConnection == remote.connection
    }
    private var ledgerName: String {
        if store.demo { return "账本规则" }
        return store.isLocal ? "本地账本" : "共享账本"
    }
    private var independentName: String { store.isLocal ? "独立规则" : "仅本机" }
    private var locked: Bool { remote.busy || store.busy || !connected }
    private var names: [String: String] {
        Dictionary((store.snapshot?.assets ?? []).map { ($0.id, $0.name) }, uniquingKeysWith: { a, _ in a })
    }
    private var allEvents: [AlertEvent] {
        let local = monitor.status.history.filter { $0.rule.project == nil }
        return (local + (connected ? remote.history : [])).sorted { $0.at > $1.at }
    }

    var body: some View {
        let catalogue = names
        let events = allEvents
        let shared = connected ? remote.rules : []
        let local = monitor.settings.rules
        let term = query.trimmingCharacters(in: .whitespacesAndNewlines)
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                Picker("提醒视图", selection: $tab) {
                    Text("提醒规则 \(shared.count + local.count)").tag(Tab.rules)
                    Text("触发历史 \(events.count)").tag(Tab.history)
                }.pickerStyle(.segmented).labelsHidden().frame(width: 235)
                Spacer()
                if connected {
                    if remote.busy { ProgressView().controlSize(.small) }
                    Button {
                        issue = nil
                        Task { await remote.refresh() }
                    } label: { Label(store.isLocal ? "刷新本地规则" : "同步共享规则", systemImage: "arrow.triangle.2.circlepath") }
                    .disabled(locked)
                }
                Button { adding = true } label: { Label("添加提醒", systemImage: "plus") }
                    .buttonStyle(.borderedProminent).disabled(store.busy || monitor.processing)
            }
            .padding(.horizontal, 20).padding(.vertical, 14)
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    controlPanel
                    if let error = issue ?? monitor.issue ?? (connected ? remote.issue : nil) {
                        Label(error, systemImage: "exclamationmark.triangle")
                            .foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
                    }
                    filters
                    if tab == .rules {
                        let remoteRows = shared.filter { matches($0, term: term, names: catalogue) }
                        let localRows = local.filter { matches($0, term: term, names: catalogue) }
                        if scope != .independent {
                            ruleSection(true, rows: remoteRows, events: events, names: catalogue, filtering: !term.isEmpty)
                        }
                        if scope != .ledger {
                            ruleSection(false, rows: localRows, events: events, names: catalogue, filtering: !term.isEmpty)
                        }
                    } else {
                        history(events, term: term, names: catalogue)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 20).padding(.vertical, 14)
            }
            .background(Color(nsColor: .windowBackgroundColor))
            .id(tab)
        }
        .onAppear { monitor.refreshState() }
        .onChange(of: monitor.historyRequest, initial: true) {
            guard monitor.historyRequest != nil else { return }
            selectedRule = nil
            scope = .all
            query = ""
            problemsOnly = false
            tab = .history
            monitor.historyRequest = nil
        }
        .onChange(of: remote.syncedAt) { issue = nil }
        .onChange(of: phase) { _, value in if value == .active { monitor.refreshState() } }
        .onChange(of: remote.connection) {
            scope = .all
            selectedRule = nil
            query = ""
            problemsOnly = false
            issue = nil
            removing = nil
            adding = false
        }
        .onChange(of: tab) { if tab == .rules { selectedRule = nil } }
        .sheet(isPresented: $adding) {
            RuleSheet(preferShared: connected && scope != .independent) { isShared in
                query = ""
                tab = .rules
                scope = isShared ? .ledger : .independent
            }
        }
        .alert("移除这条提醒？", isPresented: Binding(get: { removing != nil },
            set: { if !$0 { removing = nil } }), presenting: removing) { rule in
            Button("取消", role: .cancel) {}
            Button("确认移除", role: .destructive) {
                if rule.project != nil { submit(.remove(rule)) }
                else { monitor.change { $0.rules.removeAll { $0.id == rule.id } } }
            }
        } message: { rule in
            Text("\(rule.asset.symbol) · \(rule.conditionText)\n" +
                removalMessage(for: rule) +
                 "已在本机记录的历史仍可查阅。")
        }
    }

    private func removalMessage(for rule: MonitorRule) -> String {
        if rule.project == nil { return store.isLocal ? "将移除这条独立规则。" : "将移除本机规则。" }
        if rule.inLocalLedger { return "将从本地账本删除这条规则。" }
        return "将从共享账本删除，其他客户端也会停止使用这条规则。"
    }

    private var controlPanel: some View {
        VStack(alignment: .leading, spacing: 9) {
            HStack(spacing: 12) {
                Toggle("在后台监控价格", isOn: Binding(get: { monitor.settings.enabled }, set: { enabled in
                    Task { await monitor.setMonitoring(enabled) }
                })).toggleStyle(.switch).disabled(monitor.processing || monitor.pendingPermission != nil)
                Text(monitor.stateText).foregroundStyle(.secondary).font(.callout)
                Spacer()
                if monitor.settings.enabled {
                    if monitor.running {
                        Button("立即检查") { MonitorStore.checkNow() }
                    } else {
                        Button("启动助手") { Task { await monitor.setMonitoring(true) } }
                            .disabled(monitor.processing || monitor.pendingPermission != nil)
                    }
                }
                Button {
                    expanded.toggle()
                } label: {
                    Label("监控设置", systemImage: expanded ? "chevron.up" : "chevron.down")
                }.buttonStyle(.borderless)
            }
            NotificationPermissionRow()
            if let last = monitor.status.lastCheck {
                let summary = monitor.notificationsAllowed == true && monitor.status.notificationsAllowed == false
                    ? "通知已允许，等待下次行情检查" : monitor.status.message
                Text("上次检查 \(BoardStyle.time(last)) · \(summary)")
                    .font(.callout).foregroundStyle(.secondary).textSelection(.enabled)
            }
            if connected {
                HStack {
                    Toggle(store.isLocal ? "检查本地账本规则" : "本机也检查共享规则", isOn: Binding(get: { remote.background }, set: { value in
                        issue = nil
                        do { try remote.setBackground(value); monitor.refreshState() }
                        catch { issue = error.localizedDescription }
                    })).disabled(locked || monitor.processing)
                    Spacer()
                    Text(remote.syncedAt.map { (store.isLocal ? "上次读取 " : "上次同步 ") + BoardStyle.time($0) }
                        ?? (store.isLocal ? "尚未读取本地账本规则" : "尚未同步共享规则"))
                        .font(.callout).foregroundStyle(.secondary)
                }
                Text(store.isLocal
                    ? "开启后台监控后，助手会联网查询独立规则所需的行情。勾选后也会检查本地账本中的规则。"
                    : "与 Docker 同时检查同一规则可能重复提醒。Mac 检查需要同时打开后台监控。")
                    .font(.callout).foregroundStyle(.secondary)
                if remote.background, let problem = monitor.status.sharedError {
                    Label(problem, systemImage: store.isLocal ? "exclamationmark.triangle" : "icloud.slash").foregroundStyle(.orange).font(.callout)
                }
            }
            if expanded {
                Divider()
                HStack {
                    Toggle("登录 Mac 时自动启动助手", isOn: Binding(get: { monitor.loginEnabled }, set: { enabled in
                        Task { await monitor.setLogin(enabled) }
                    })).disabled(!monitor.settings.enabled || monitor.processing)
                    Spacer()
                    Picker("检查间隔", selection: Binding(get: { monitor.settings.intervalMinutes }, set: { minutes in
                        monitor.change { $0.intervalMinutes = minutes }
                    })) {
                        ForEach([1, 5, 15, 30, 60], id: \.self) { Text("每 \($0) 分钟").tag($0) }
                    }.fixedSize()
                }
                if monitor.requiresApproval {
                    Button("在系统设置中允许登录项") { SMAppService.openSystemSettingsLoginItems() }
                }
                Text("助手会在关闭主窗口后继续检查，睡眠期间暂停，唤醒时重新取价。请允许助手发送系统通知。")
                    .font(.callout).foregroundStyle(.secondary)
            }
        }
        .padding(14)
        .background(.background, in: RoundedRectangle(cornerRadius: 12))
    }

    private var filters: some View {
        HStack(spacing: 12) {
            if tab == .history, let rule = selectedRule {
                Text(rule.asset.symbol + " · " + rule.conditionText)
                    .lineLimit(1).help(rule.conditionText)
                Button("查看全部历史") { selectedRule = nil; scope = .all; query = ""; problemsOnly = false }
                    .buttonStyle(.link)
            } else {
                Picker("来源", selection: $scope) {
                    Text("全部来源").tag(Scope.all)
                    Text(ledgerName).tag(Scope.ledger)
                    Text(independentName).tag(Scope.independent)
                }.labelsHidden().frame(width: 122)
                BoardSearch(query: $query)
            }
            Spacer()
            if tab == .history {
                Toggle("仅看异常", isOn: $problemsOnly)
            }
        }
    }

    private func matches(_ rule: MonitorRule, term: String, names: [String: String]) -> Bool {
        term.isEmpty || rule.asset.symbol.localizedCaseInsensitiveContains(term)
            || names[rule.asset.id]?.localizedCaseInsensitiveContains(term) == true
    }

    private func ruleSection(_ ledger: Bool, rows: [MonitorRule], events: [AlertEvent],
                             names: [String: String], filtering: Bool) -> some View {
        let title = ledger ? ledgerName : (store.isLocal ? "独立规则" : "本机规则")
        let icon = ledger ? (store.isLocal || store.demo ? "internaldrive" : "icloud") : "desktopcomputer"
        return VStack(alignment: .leading, spacing: 9) {
            HStack {
                Label(title, systemImage: icon)
                    .font(.headline)
                Text("\(rows.count) 条").font(.callout).foregroundStyle(.secondary)
            }
            if ledger && !connected {
                Text(store.demo ? "打开本地账本或连接共享账本后，可管理其中的提醒。" : "正在打开账本，请稍候。")
                    .foregroundStyle(.secondary)
            } else if rows.isEmpty {
                Text(emptyRules(ledger: ledger, filtering: filtering))
                    .foregroundStyle(.secondary)
            } else {
                ForEach(rows) { rule in
                    Divider()
                    let last = events.first { $0.rule.historyID == rule.historyID && $0.rule.project == rule.project }
                    AlertRuleRow(rule: rule, name: names[rule.asset.id], latest: last, checkingShared: remote.background,
                                 locked: ledger ? locked : monitor.processing,
                                 showHistory: {
                                     selectedRule = rule
                                     problemsOnly = false
                                     tab = .history
                                 }, toggle: { enabled in setEnabled(rule, enabled) },
                                 remove: { removing = rule })
                }
            }
        }
        .padding(16).frame(maxWidth: .infinity, alignment: .leading)
        .background(.background, in: RoundedRectangle(cornerRadius: 12))
    }

    private func emptyRules(ledger: Bool, filtering: Bool) -> String {
        if filtering { return "未找到匹配的提醒。" }
        if !ledger { return store.isLocal ? "还没有独立规则。" : "还没有本机规则。" }
        if remote.busy { return "正在读取\(ledgerName)规则…" }
        if remote.issue != nil { return "暂时无法读取\(ledgerName)规则，请刷新重试。" }
        return "\(ledgerName)中还没有提醒规则。"
    }

    private func history(_ events: [AlertEvent], term: String, names: [String: String]) -> some View {
        let rows = events.filter { event in
            guard !problemsOnly || event.outcome.isProblem else { return false }
            if let selectedRule {
                return event.rule.historyID == selectedRule.historyID && event.rule.project == selectedRule.project
            }
            guard scope == .all || (scope == .independent) == (event.rule.project == nil) else { return false }
            return matches(event.rule, term: term, names: names)
        }
        return LazyVStack(alignment: .leading, spacing: 10) {
            Text(store.isLocal
                ? "本地账本与独立规则的记录按时间倒序排列。导入的规则只能显示上次触发时间，系统受理通知后仍可能不显示横幅。"
                : "按触发时间从新到旧排列。共享表只提供最近一次触发，本机保留每次同步观察到的记录。系统已受理不代表横幅已显示。")
                .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            if rows.isEmpty {
                ContentUnavailableView("暂无匹配的触发记录", systemImage: "clock",
                    description: Text(problemsOnly ? "当前筛选范围内没有异常记录。" : "达到条件后，这里会显示当时的规则和通知结果。"))
                    .padding(.vertical)
            } else {
                ForEach(rows) { event in AlertHistoryRow(event: event) }
            }
        }
    }

    private func setEnabled(_ rule: MonitorRule, _ enabled: Bool) {
        if rule.project != nil { submit(.setEnabled(rule, enabled)); return }
        monitor.change { settings in
            guard let index = settings.rules.firstIndex(where: { $0.id == rule.id }) else { return }
            if enabled && monitor.alreadyFired(rule) { settings.rules[index].rearmLocal() }
            settings.rules[index].enabled = enabled
        }
    }

    private func submit(_ change: AlertChange) {
        guard !locked else { return }
        issue = nil
        Task {
            do { try await remote.apply(change) }
            catch { issue = error.localizedDescription }
        }
    }
}

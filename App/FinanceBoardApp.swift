import SwiftUI

enum Page: String, CaseIterable, Identifiable {
    case overview = "资产总览"
    case holdings = "我的持仓"
    case performance = "收益分析"
    case history = "历史行情"
    case records = "交易记录"
    case accounts = "账户管理"
    case assets = "资产管理"
    case alerts = "价格提醒"
    case assistant = "问我的持仓"
    var id: String { rawValue }
    var icon: String {
        switch self {
        case .overview: "square.grid.2x2"
        case .holdings: "chart.pie"
        case .performance: "chart.xyaxis.line"
        case .history: "calendar.badge.clock"
        case .records: "list.bullet.rectangle"
        case .accounts: "wallet.pass"
        case .assets: "square.stack.3d.up"
        case .alerts: "bell"
        case .assistant: "bubble.left.and.text.bubble.right"
        }
    }
}

struct FinanceBoardApplication: App {
    @NSApplicationDelegateAdaptor(WindowDelegate.self) var delegate
    @StateObject private var store = BoardStore()
    @StateObject private var monitor = MonitorController()
    @StateObject private var remote = SharedAlerts()
    @State private var settings = false
    var body: some Scene {
        Window("Finance Board", id: "finance-board") {
            RootView(settings: $settings)
                .environmentObject(store)
                .environmentObject(monitor)
                .environmentObject(remote)
                .tint(BoardStyle.emerald)
                .frame(minWidth: 1010, minHeight: 630)
        }
        .defaultSize(width: 1210, height: 780)
        .commands {
            CommandGroup(replacing: .appSettings) {
                Button("账本与数据…") { settings = true }.keyboardShortcut(",").disabled(store.busy || remote.writing)
            }
            CommandGroup(after: .newItem) {
                Button("刷新账本与行情") { Task { await store.sync() } }
                    .keyboardShortcut("r").disabled(store.demo || store.busy || remote.writing || settings)
            }
        }
    }
}

final class WindowDelegate: NSObject, NSApplicationDelegate {
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }
}

struct RootView: View {
    @EnvironmentObject var store: BoardStore
    @EnvironmentObject var monitor: MonitorController
    @EnvironmentObject var remote: SharedAlerts
    @State private var page: Page? = .overview
    @State private var warningRequest: (source: UUID, target: WarningTarget)?
    @State private var recording = false
    @Binding var settings: Bool

    var body: some View {
        NavigationSplitView {
            List(selection: $page) {
                Section("投资组合") {
                    ForEach([Page.overview, .holdings, .performance, .history, .records, .assets, .accounts]) { item in
                        Label(item.rawValue, systemImage: item.icon).tag(item)
                    }
                }
                Section("工具") {
                    ForEach([Page.alerts, .assistant]) { item in
                        Label(item.rawValue, systemImage: item.icon).tag(item)
                    }
                }
            }
            .navigationSplitViewColumnWidth(min: 174, ideal: 200, max: 250)
            .safeAreaInset(edge: .bottom) {
                VStack(alignment: .leading, spacing: 13) {
                    Button { page = .alerts } label: {
                        HStack {
                            Circle().fill(monitor.running ? BoardStyle.emerald : .secondary.opacity(0.6))
                                .frame(width: 8, height: 8)
                            Text(monitor.stateText).font(.callout)
                        }
                    }.buttonStyle(.plain)
                    Divider()
                    Button { settings = true } label: {
                        VStack(alignment: .leading, spacing: 4) {
                            Label("账本与数据", systemImage: "externaldrive")
                            Text(store.sourceName).font(.caption).foregroundStyle(.secondary)
                        }
                    }.buttonStyle(.plain).disabled(store.busy || remote.writing)
                }.padding(16)
            }
        } detail: {
            VStack(spacing: 0) {
                if store.demo {
                    HStack {
                        Label("示例账本", systemImage: "book.closed").fontWeight(.medium)
                        Text("虚构数据 · 改动仅本次有效").foregroundStyle(.secondary)
                        Spacer()
                        Button("连接我的账本…") { settings = true }.disabled(store.busy)
                    }.padding(.horizontal, 22).padding(.vertical, 9).background(BoardStyle.emerald.opacity(0.08))
                }
                if store.isLocal, let ledger = store.snapshot, ledger.accounts.isEmpty && ledger.assets.isEmpty {
                    HStack {
                        Label("本地账本已就绪", systemImage: "internaldrive")
                        Text("可以从已有文件导入，或先添加账户和资产。").foregroundStyle(.secondary)
                        Spacer()
                        Button("导入 CSV 或 SQL…") { settings = true }.disabled(store.busy)
                    }.padding(.horizontal, 22).padding(.vertical, 9).background(BoardStyle.emerald.opacity(0.08))
                }
                if let message = store.error ?? store.notice {
                    HStack {
                        Text(message).font(.callout).foregroundStyle(store.error == nil ? Color.secondary : .orange)
                        Spacer()
                        Button { store.error = nil; store.notice = nil } label: { Image(systemName: "xmark") }
                            .buttonStyle(.plain).accessibilityLabel("关闭提示")
                    }.padding(.horizontal, 22).padding(.vertical, 7)
                }
                content.frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            .navigationTitle((page ?? .overview).rawValue)
            .toolbar {
                if store.historyRunning {
                    Button { page = .history } label: {
                        HStack {
                            ProgressView().controlSize(.small)
                            Text(store.historyProgress.map { "补行情 \($0.completed)/\($0.total)" } ?? "检查历史行情")
                        }
                    }.help("查看历史行情下载进度")
                }
                if store.busy {
                    ProgressView().controlSize(.small)
                    Text(store.saving ? "正在保存" : "正在同步").foregroundStyle(.secondary)
                }
                Button { recording = true } label: {
                    Label("记一笔", systemImage: "plus.circle.fill").labelStyle(.titleAndIcon)
                }
                .keyboardShortcut("n")
                .help("录入买入、卖出或分红 ⌘N")
                .disabled(!store.canEdit || settings || recording)
                Button { Task { await store.sync() } } label: {
                    Label("刷新账本与行情", systemImage: "arrow.clockwise")
                }.help("同步账本并获取最新报价 ⌘R").disabled(store.demo || store.busy || remote.writing || settings)
                Button { settings = true } label: {
                    Label("账本与数据", systemImage: "gearshape")
                }.help("账本与数据").disabled(store.busy || remote.writing)
            }
        }
        .sheet(isPresented: $settings) { DataSourceSheet().environmentObject(store).environmentObject(monitor) }
        .sheet(isPresented: $recording) {
            if let snapshot = store.snapshot {
                TransactionSheet(snapshot: snapshot).environmentObject(store)
            }
        }
        .task {
            monitor.refreshState()
            if !store.demo && store.snapshot == nil { await store.sync(refreshMarket: false) }
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(3600)) } catch { break }
                if !store.busy && !store.historyRunning { store.scheduleHistory() }
            }
        }
        .onChange(of: page) { _, next in
            if next != warningRequest?.target.page { warningRequest = nil }
        }
        .onChange(of: store.sourceRevision) { warningRequest = nil }
        .onChange(of: store.showHistory) { page = .history }
        .onChange(of: store.alertConnection, initial: true) {
            monitor.refreshState()
            remote.connect(store.alertConnection, monitor: monitor)
        }
        .onReceive(monitor.$status) { remote.observe($0) }
        .onChange(of: monitor.historyRequest, initial: true) {
            if monitor.historyRequest != nil { page = .alerts }
        }
        .onChange(of: store.snapshot?.asOf) {
            if store.alertConnection == remote.connection && remote.connection != nil {
                Task { await remote.refresh() }
            }
        }
    }

    private func inspect(_ target: WarningTarget) {
        warningRequest = (store.sourceRevision, target)
        page = target.page
    }

    @ViewBuilder var content: some View {
        if page == .alerts {
            AlertsView()
                .task(id: store.alertConnection) {
                    while !Task.isCancelled, store.alertConnection != nil {
                        if remote.syncedAt.map({ Date().timeIntervalSince($0) > 10 }) ?? true {
                            await remote.refresh()
                        }
                        do { try await Task.sleep(for: .seconds(60)) } catch { return }
                    }
                }
        } else if let snapshot = store.snapshot {
            // A new ledger must not be seeded with the previous ledger's filter,
            // even in the first render before onChange clears the old request.
            let warningTarget = warningRequest?.source == store.sourceRevision ? warningRequest?.target : nil
            switch page ?? .overview {
            case .overview: OverviewView(snapshot: snapshot, inspect: inspect)
            case .holdings: HoldingsView(snapshot: snapshot, target: warningTarget).id(store.sourceRevision)
            case .performance: PerformanceView(snapshot: snapshot, inspect: inspect)
            case .history: HistoryManagementView(symbol: warningTarget?.symbol ?? "").id(store.sourceRevision)
            case .records: RecordsView(snapshot: snapshot, target: warningTarget).id(store.sourceRevision)
            case .accounts: AccountsView(snapshot: snapshot)
            case .assets: AssetsView(snapshot: snapshot)
            case .assistant: ChatView(snapshot: snapshot, history: store.chat).id(store.sourceRevision)
            case .alerts: EmptyView()
            }
        } else if store.busy {
            ProgressView("正在读取账本…")
        } else {
            ContentUnavailableView {
                Label("暂时无法读取账本", systemImage: "externaldrive.badge.exclamationmark")
            } actions: {
                Button("选择数据源…") { settings = true }
                Button("重新连接") { Task { await store.sync() } }
            }
        }
    }
}

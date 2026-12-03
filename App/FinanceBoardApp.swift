import SwiftUI

enum Page: String, CaseIterable, Identifiable {
    case overview = "资产总览"
    case holdings = "我的持仓"
    case performance = "收益分析"
    case records = "交易记录"
    case alerts = "价格提醒"
    case assistant = "问我的持仓"
    var id: String { rawValue }
    var icon: String {
        switch self {
        case .overview: "square.grid.2x2"
        case .holdings: "chart.pie"
        case .performance: "chart.xyaxis.line"
        case .records: "list.bullet.rectangle"
        case .alerts: "bell"
        case .assistant: "bubble.left.and.text.bubble.right"
        }
    }
}

struct FinanceBoardApplication: App {
    @NSApplicationDelegateAdaptor(WindowDelegate.self) var delegate
    @StateObject private var store = BoardStore()
    @StateObject private var monitor = MonitorController()
    @State private var settings = false
    var body: some Scene {
        Window("Finance Board", id: "finance-board") {
            RootView(settings: $settings)
                .environmentObject(store)
                .environmentObject(monitor)
                .tint(BoardStyle.emerald)
                .frame(minWidth: 1010, minHeight: 630)
        }
        .defaultSize(width: 1210, height: 780)
        .commands {
            CommandGroup(replacing: .appSettings) {
                Button("数据源设置…") { settings = true }.keyboardShortcut(",")
            }
            CommandGroup(after: .newItem) {
                Button("刷新账本与行情") { Task { await store.sync() } }
                    .keyboardShortcut("r").disabled(store.demo || store.busy)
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
    @State private var page: Page? = .overview
    @Binding var settings: Bool

    var body: some View {
        NavigationSplitView {
            List(selection: $page) {
                Section("投资组合") {
                    ForEach([Page.overview, .holdings, .performance, .records]) { item in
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
                        Label(store.demo ? "连接我的账本" : "数据源设置", systemImage: "externaldrive")
                    }.buttonStyle(.plain)
                }.padding(16)
            }
        } detail: {
            VStack(spacing: 0) {
                if store.demo {
                    HStack {
                        Label("示例账本", systemImage: "book.closed").fontWeight(.medium)
                        Text("当前显示虚构数据").foregroundStyle(.secondary)
                        Spacer()
                        Button("连接我的账本…") { settings = true }.disabled(store.busy)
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
                if store.busy {
                    ProgressView().controlSize(.small)
                    Text("正在同步").foregroundStyle(.secondary)
                }
                Button { Task { await store.sync() } } label: {
                    Label("刷新账本与行情", systemImage: "arrow.clockwise")
                }.help("同步账本并获取最新报价 ⌘R").disabled(store.demo || store.busy)
                Button { settings = true } label: {
                    Label("数据源设置", systemImage: "gearshape")
                }.help("数据源设置").disabled(store.busy)
            }
        }
        .sheet(isPresented: $settings) { DataSourceSheet().environmentObject(store) }
        .task {
            monitor.refreshState()
            if !store.demo && store.snapshot == nil { await store.sync() }
        }
    }

    @ViewBuilder var content: some View {
        if page == .alerts {
            AlertsView()
        } else if let snapshot = store.snapshot {
            switch page ?? .overview {
            case .overview: OverviewView(snapshot: snapshot)
            case .holdings: HoldingsView(snapshot: snapshot)
            case .performance: PerformanceView(snapshot: snapshot)
            case .records: RecordsView(snapshot: snapshot)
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

struct DataSourceSheet: View {
    @EnvironmentObject var store: BoardStore
    @Environment(\.dismiss) var dismiss
    @State private var source = BoardStore.defaultFile

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            Text("连接我的账本").font(.title2.weight(.semibold))
            Text("选择旧版后端的 .env 文件。独立的本机读取进程会使用其中的数据库配置，同步账户、交易和行情快照。只保存文件位置，账本按只读方式打开。")
                .fixedSize(horizontal: false, vertical: true)
            HStack {
                Text(source.path).font(.callout.monospaced()).lineLimit(2).truncationMode(.middle)
                Spacer()
                Button("选择文件…") {
                    let panel = NSOpenPanel()
                    panel.showsHiddenFiles = true
                    panel.directoryURL = source.deletingLastPathComponent()
                    panel.canChooseDirectories = false
                    panel.allowsMultipleSelection = false
                    if panel.runModal() == .OK, let url = panel.url { source = url }
                }
            }.padding(12).background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 10))
            Text("同步时会向相应行情服务查询公开标的代码和计价币种。只有在 AI 页面主动发送问题后，持仓比例摘要才会交给所选模型。")
                .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            HStack {
                if !store.demo { Button("断开并切回示例") { store.useDemo(); dismiss() } }
                Spacer()
                Button("取消") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("连接并同步") {
                    let url = source
                    dismiss()
                    Task { await store.sync(file: url) }
                }.keyboardShortcut(.defaultAction)
            }
        }
        .padding(26).frame(width: 500)
        .onAppear { source = store.connectedFile ?? BoardStore.defaultFile }
    }
}

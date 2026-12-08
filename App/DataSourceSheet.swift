import SwiftUI
import UniformTypeIdentifiers

struct DataSourceSheet: View {
    @EnvironmentObject private var store: BoardStore
    @EnvironmentObject private var remote: SharedAlerts
    @Environment(\.dismiss) private var dismiss
    @State private var source = BoardStore.defaultFile
    @State private var tab = 0
    @State private var working = false
    @State private var counts = [String:Int]()
    @State private var selection = Set(LocalTable.all.map(\.name))
    @State private var plan: ImportPlan?
    @State private var message: String?
    @State private var problem: String?
    @State private var exported: URL?
    private var locked: Bool { working || store.busy || remote.writing }

    var body: some View {
        VStack(alignment: .leading, spacing: 15) {
            HStack {
                Text("账本与数据").font(.title2.bold())
                Spacer()
                Label("当前 · " + store.sourceName, systemImage: store.isLocal ? "internaldrive" : store.demo ? "book" : "icloud")
                    .font(.callout.weight(.medium)).foregroundStyle(BoardStyle.emerald)
            }
            Picker("位置", selection: $tab) {
                Text("本地账本").tag(0)
                Text("Supabase").tag(1)
                Text("示例账本").tag(2)
                Text("通知").tag(3)
            }.pickerStyle(.segmented).labelsHidden().disabled(locked || plan != nil)
            Group {
                if tab == 0 { localTab }
                else if tab == 1 { cloudTab }
                else if tab == 3 {
                    NotificationPermissionRow()
                    Text("价格提醒由「Finance Board 价格提醒」助手发送。授权不会开启后台监控或登录项。要持续检查行情，请在「价格提醒」页面打开后台监控。")
                        .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
                else {
                    Text("示例数据只供试用。退出或切换后，会丢弃对示例的改动，不会删除本地或共享账本。独立提醒仍按原设置运行。")
                    Button("使用示例账本") {
                        if store.useDemo() { dismiss() } else { problem = store.error }
                    }.disabled(store.demo)
                }
            }
            .disabled(locked)
            if let info = problem ?? message {
                HStack {
                    Text(info).font(.callout).foregroundStyle(problem == nil ? Color.secondary : .orange)
                        .fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
                    if let exported {
                        Button("在访达中显示") { NSWorkspace.shared.activateFileViewerSelecting([exported]) }
                    }
                }
            }
            Divider()
            HStack {
                if locked {
                    ProgressView().controlSize(.small)
                    Text("正在处理…").foregroundStyle(.secondary)
                }
                Spacer()
                Button("完成") { dismiss() }.keyboardShortcut(.cancelAction).disabled(locked)
            }
        }
        .padding(24).frame(width: 610)
        .interactiveDismissDisabled(locked)
        .task {
            source = store.connectedFile ?? BoardStore.defaultFile
            if store.isLocal { await countRows() }
        }
        .onChange(of: tab) { resetFeedback() }
    }

    @ViewBuilder private var localTab: some View {
        HStack {
            VStack(alignment: .leading, spacing: 4) {
                Label("仅存于此 Mac", systemImage: "internaldrive").font(.headline)
                Text(LocalDatabase.location.path).font(.caption.monospaced()).foregroundStyle(.secondary)
                    .lineLimit(2).textSelection(.enabled)
            }
            Spacer()
            Button("打开数据目录") {
                NSWorkspace.shared.open(MonitorStore.folder)
            }.disabled(!FileManager.default.fileExists(atPath: MonitorStore.folder.path))
        }
        if !store.isLocal || store.snapshot == nil {
            Text("本地账本可离线记账。切换后停止检查原账本的提醒，原有数据保留。首次使用时会建立空账本，之后可导入 Supabase 的 CSV 或 SQL 文件。")
                .fixedSize(horizontal: false, vertical: true)
            Button("打开本地账本") {
                run {
                    await store.openLocal()
                    guard store.isLocal, store.error == nil else { throw BoardError(store.error ?? "无法打开本地账本。") }
                    await countRows()
                }
            }.buttonStyle(.borderedProminent)
        } else if let plan {
            Text("导入预览").font(.headline)
            Grid(alignment: .leading, horizontalSpacing: 24, verticalSpacing: 7) {
                GridRow { Text("表格"); Text("新增"); Text("相同记录，跳过") }.foregroundStyle(.secondary)
                ForEach(LocalTable.all.filter { plan.summary.added[$0.name] != nil }) { table in
                    GridRow {
                        Text(table.title)
                        Text(String(plan.summary.added[table.name] ?? 0))
                        Text(String(plan.summary.skipped[table.name] ?? 0))
                    }
                }
            }.monospacedDigit()
            Text("只向本地账本新增记录。确认后整批保存，任何一行出错都会撤销本批次。")
                .foregroundStyle(.secondary)
            if plan.summary.added["transactions", default: 0] > 0 {
                Toggle("自动联网补齐公开标的历史行情", isOn: store.automaticHistoryBinding)
                Text("按公开代码、日期区间和所需币种查询，不发送账户、数量或成本。自定义资产只使用手工价格。此设置也用于以后打开账本和录入交易。")
                    .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            if plan.summary.added["alert_rules", default: 0] > 0, remote.background {
                Text("已开启本地账本提醒检查。导入的启用规则会参与后台检查。").foregroundStyle(.orange)
            }
            HStack {
                Button("取消导入") { self.plan = nil; resetFeedback() }
                Spacer()
                Button("确认导入 \(plan.summary.count) 条") { commit(plan) }
                    .buttonStyle(.borderedProminent).disabled(plan.summary.count == 0)
            }
        } else {
            HStack {
                Text("本地数据").font(.headline)
                Spacer()
                Button("导入 CSV 或 SQL…") { chooseFiles() }.buttonStyle(.borderedProminent)
            }
            VStack(spacing: 8) {
                HStack {
                    Toggle("全选导出", isOn: Binding(get: { selection.count == LocalTable.all.count },
                        set: { selection = $0 ? Set(LocalTable.all.map(\.name)) : [] })).toggleStyle(.checkbox)
                    Spacer()
                    Text("现有记录").foregroundStyle(.secondary)
                }
                Divider()
                ForEach(LocalTable.all) { table in
                    HStack {
                        Toggle(table.title, isOn: Binding(get: { selection.contains(table.name) }, set: {
                            if $0 { selection.insert(table.name) } else { selection.remove(table.name) }
                        })).toggleStyle(.checkbox).frame(width: 124, alignment: .leading)
                        Text(table.name).font(.caption.monospaced()).foregroundStyle(.secondary)
                        Spacer()
                        Text(counts[table.name].map(String.init) ?? "—").monospacedDigit()
                    }
                }
            }.padding(13).background(.quaternary.opacity(0.45), in: RoundedRectangle(cornerRadius: 10))
            HStack {
                Text("已选 \(selection.count) 张表").foregroundStyle(.secondary)
                Spacer()
                Button("导出 CSV…") { chooseDestination(sql: false) }
                Button("导出 SQL…") { chooseDestination(sql: true) }
            }.disabled(selection.isEmpty)
            Text("导出文件为明文。完整迁移请全选，独立提醒、通知历史和设置另存于数据目录。可在「历史行情」关闭自动联网补齐。刷新、搜索、价格监控与 AI 对话会访问相应服务。")
                .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
    }

    @ViewBuilder private var cloudTab: some View {
        Text("使用已有的 Supabase 账本。保存到共享账本的操作会影响其他客户端。切换账本不会在本地与云端之间复制数据。")
        HStack {
            Text(source.path).font(.callout.monospaced()).lineLimit(2).truncationMode(.middle)
            Spacer()
            Button("选择配置文件…") {
                let panel = NSOpenPanel()
                panel.showsHiddenFiles = true
                panel.directoryURL = source.deletingLastPathComponent()
                if panel.runModal() == .OK, let url = panel.url { source = url }
            }
        }.padding(12).background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 10))
        Text("连接后会记住配置文件位置，下次打开时联网同步。密钥继续保留在原文件。")
            .font(.callout).foregroundStyle(.secondary)
        Button("连接并同步") {
            run {
                await store.sync(file: source)
                if let error = store.error { throw BoardError(error) }
                dismiss()
            }
        }.buttonStyle(.borderedProminent)
    }

    private func resetFeedback() { message = nil; problem = nil; exported = nil }

    private func run(_ body: @escaping @MainActor () async throws -> Void) {
        guard !locked else { return }
        resetFeedback()
        working = true
        Task { @MainActor in
            defer { working = false }
            do { try await body() }
            catch { problem = error.localizedDescription }
        }
    }

    private func countRows() async {
        do { counts = try await Task.detached { try LocalDatabase().counts() }.value }
        catch { problem = error.localizedDescription }
    }

    private func chooseFiles() {
        let panel = NSOpenPanel()
        panel.title = "选择 Supabase 导出的账本数据"
        panel.message = "可同时选择多张 CSV 表，或选择带列名的 INSERT / COPY 纯文本 SQL。"
        panel.allowedContentTypes = [.commaSeparatedText, UTType(filenameExtension: "sql") ?? .plainText]
        panel.allowsMultipleSelection = true
        panel.prompt = "预览导入"
        guard panel.runModal() == .OK else { return }
        let files = panel.urls
        run {
            plan = try await Task.detached {
                let batches = try LedgerTransfer.parse(files)
                return try LocalDatabase().preview(batches)
            }.value
        }
    }

    private func commit(_ pending: ImportPlan) {
        run {
            try await Task.detached { try LocalDatabase().commit(pending) }.value
            plan = nil
            await store.openLocal()
            await countRows()
            await remote.refresh()
            if remote.background { MonitorStore.checkNow() }
            if let error = store.error { problem = "导入已保存，重新读取失败。\(error)" }
            else { message = "已向本地账本新增 \(pending.summary.count) 条记录。" }
        }
    }

    private func chooseDestination(sql: Bool) {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.prompt = "导出到此处"
        panel.message = sql ? "生成一份 SQL 数据文件，包含选中表的 INSERT 数据。" : "在新文件夹中为每张选中的表生成一份 CSV。"
        guard panel.runModal() == .OK, let directory = panel.url else { return }
        let stamp = LocalDatabase.stamp(Date()).replacingOccurrences(of: ":", with: "-")
        let url = directory.appendingPathComponent("FinanceBoard-" + stamp + (sql ? ".sql" : ""))
        let tables = selection
        run {
            let count = try await Task.detached {
                let snapshot = try LocalDatabase().export(tables)
                try LocalExport.write(snapshot, sql: sql, to: url)
                return snapshot.reduce(0) { $0 + $1.rows.count }
            }.value
            exported = url
            message = "已导出 \(tables.count) 张表，共 \(count) 条记录。"
        }
    }
}

import SwiftUI

extension LedgerProcess {
    struct AlertRequest: Codable {
        let connection: AlertConnection
        let change: AlertChange?
    }

    static func serveAlerts(writing: Bool) async {
        var result = Result()
        var local = false
        do {
            let input = FileHandle.standardInput.readDataToEndOfFile()
            let request = try JSONDecoder().decode(AlertRequest.self, from: input)
            local = request.connection.isLocal
            guard writing == (request.change != nil) else { throw LedgerIssue.invalidConfig }
            if let change = request.change {
                guard change.rule.project == request.connection.project else { throw LedgerIssue.changed }
                try await AlertAPI.apply(change, connection: request.connection)
                result.committed = true
            } else {
                result.rules = try await AlertAPI.load(request.connection)
            }
        } catch let issue as LocalFailure { result.failure = issue.localizedDescription }
        catch let issue as AlertAPIError {
            result.failure = local ? "本地账本提醒格式异常，请核对规则和关联资产。" : issue.localizedDescription
        }
        catch let issue as LedgerIssue { result.failure = issue.localizedDescription }
        catch { result.failure = writing ? "未确认保存结果，请刷新账本提醒后核对。" : "提醒读取失败，请核对账本设置。" }
        if let data = try? JSONEncoder().encode(result) { FileHandle.standardOutput.write(data) }
    }

    static func alerts(_ connection: AlertConnection, change: AlertChange? = nil) async throws -> [MonitorRule] {
        let payload = try JSONEncoder().encode(AlertRequest(connection: connection, change: change))
        let result = try await run(writing: change != nil, payload: payload, alerts: true)
        if let failure = result.failure { throw BoardError(failure) }
        if change != nil && result.committed == true { return [] }
        guard let rules = result.rules, change == nil, rules.allSatisfy({ $0.project == connection.project })
        else { throw BoardError("账本提醒返回结果不完整，请刷新后核对。") }
        return rules
    }
}

@MainActor
final class SharedAlerts: ObservableObject {
    @Published private(set) var connection: AlertConnection?
    @Published private(set) var rules: [MonitorRule] = []
    @Published private(set) var history: [AlertEvent] = []
    @Published private(set) var busy = false
    @Published private(set) var writing = false
    @Published private(set) var syncedAt: Date?
    @Published private(set) var issue: String?
    @Published private(set) var background = false
    private weak var monitor: MonitorController?
    private var archive = AlertArchive()
    private var archiveError: String?
    private var generation = UUID()

    func connect(_ next: AlertConnection?, monitor: MonitorController) {
        self.monitor = monitor
        guard connection != next else { return }
        generation = UUID()
        connection = next
        rules = []
        syncedAt = nil
        history = []
        issue = nil
        busy = false
        writing = false
        background = next != nil && monitor.settings.sharedLedger == next
        guard next != nil else { return }
        do {
            archive = try AlertArchive.read()
            archiveError = nil
        } catch {
            archiveError = "无法读取本机保存的提醒历史。旧文件已保留，本次只在内存显示新增记录。"
        }
        observe(monitor.status)
        Task { await refresh() }
    }

    func observe(_ journal: MonitorStatus) {
        guard let connection else { return }
        let enabled = monitor?.settings.sharedLedger == connection
        if background != enabled { background = enabled }
        let timeline = archive.timeline(project: connection.project, journal: journal.history)
        if history != timeline { history = timeline }
        // A confirmed notification may change is_active and the exact timestamp
        // used by the next conditional edit. Read those values from the active ledger.
        if background && !busy && journal.sharedSyncedAt != nil,
           journal.sharedRules.allSatisfy({ $0.project == connection.project }),
           journal.sharedRules != rules,
           max(journal.sharedSyncedAt ?? .distantPast,
               journal.history.first(where: { $0.rule.project == connection.project && $0.outcome == .accepted })?.at
                 ?? .distantPast) > (syncedAt ?? .distantPast) {
            Task { await refresh() }
        }
    }

    func setBackground(_ value: Bool) throws {
        guard let monitor, let connection else { throw BoardError("请先打开账本。") }
        guard monitor.change({ $0.sharedLedger = value ? connection : nil }) else {
            throw BoardError(monitor.issue ?? "无法保存后台监控设置。")
        }
        background = value
    }

    func refresh() async {
        guard let connection, !busy else { return }
        let token = generation
        busy = true
        defer { if token == generation { busy = false } }
        await load(connection, generation: token)
    }

    private func load(_ source: AlertConnection, generation token: UUID, afterWrite: Bool = false) async {
        do {
            let rows = try await LedgerProcess.alerts(source)
            guard token == generation else { return }
            rules = rows
            syncedAt = Date()
            if archive.observe(rows), archiveError == nil {
                do { try MonitorStore.write(archive, to: AlertArchive.filename) }
                catch { archiveError = "无法保存账本触发历史，新增记录本次仅在内存中可见。" }
            }
            if let monitor { observe(monitor.status) }
            issue = archiveError
        } catch {
            guard token == generation else { return }
            let name = source.isLocal ? "本地账本" : "共享账本"
            issue = afterWrite ? "\(name)规则已保存，暂时无法读回。请刷新后核对，勿重复提交。" :
                "\(name)提醒未更新。\(error.localizedDescription)"
        }
    }

    func apply(_ change: AlertChange) async throws {
        guard let source = connection, !busy, change.rule.project == source.project else {
            throw BoardError("正在读取提醒或已切换账本，请核对后再操作。")
        }
        let token = generation
        busy = true
        writing = true
        defer { if token == generation { busy = false; writing = false } }
        do {
            _ = try await LedgerProcess.alerts(source, change: change)
        } catch {
            if token == generation { issue = error.localizedDescription }
            throw error
        }
        guard token == generation else { return }
        if background { MonitorStore.checkNow() }
        await load(source, generation: token, afterWrite: true)
    }
}

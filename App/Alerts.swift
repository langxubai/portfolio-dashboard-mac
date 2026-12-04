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
    @Published var historyRequest: UUID? = CommandLine.arguments.contains("--alert-history") ? UUID() : nil

    var stateText: String {
        guard settings.enabled else { return "后台监控已关闭" }
        return running ? "后台监控运行中" : "助手未运行"
    }

    init() {
        DistributedNotificationCenter.default().addObserver(
            self, selector: #selector(requestHistory), name: MonitorStore.showHistory, object: nil)
        DistributedNotificationCenter.default().addObserver(
            self, selector: #selector(refreshState), name: MonitorStore.statusChanged, object: nil)
        let center = NSWorkspace.shared.notificationCenter
        for name in [NSWorkspace.didTerminateApplicationNotification, NSWorkspace.didLaunchApplicationNotification] {
            center.addObserver(self, selector: #selector(appChanged(_:)), name: name, object: nil)
        }
        refreshState()
    }

    @objc private func requestHistory() { historyRequest = UUID() }

    @objc private func appChanged(_ note: Notification) {
        if let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
           app.bundleIdentifier == Self.bundleID { refreshState() }
    }

    @objc func refreshState() {
        settings = MonitorStore.settings()
        var journal = MonitorStore.status()
        journal.recoverLegacy(settings.rules)
        status = journal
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
        !rule.kind.isWindowed && status.lastTriggered[rule.id] != nil
    }
}

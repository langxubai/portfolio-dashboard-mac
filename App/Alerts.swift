import SwiftUI
import ServiceManagement

@MainActor
final class MonitorController: ObservableObject {
    private static let bundleID = "dev.financeboard.mac.monitor"
    private let login = SMAppService.loginItem(identifier: bundleID)
    @Published private(set) var settings = MonitorStore.settings()
    @Published private(set) var status = MonitorStore.status()
    @Published private(set) var running = false
    @Published private(set) var permission: NotificationPermission?
    @Published private(set) var permissionIssue: String?
    @Published private(set) var pendingPermission: PermissionRequest?
    private var permissionTimeout: Task<Void, Never>?
    private var returningFromSettings = false
    private var helperURL: URL {
        Bundle.main.bundleURL.appendingPathComponent("Contents/Library/LoginItems/FinanceBoardMonitor.app")
    }
    var notificationsAllowed: Bool? {
        switch permission {
        case .allowed: return true
        case .denied, .notDetermined: return false
        default: return status.notificationsAllowed
        }
    }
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
            self, selector: #selector(permissionReply(_:)), name: PermissionRequest.replySignal, object: nil)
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
        // A new check can reflect approval from the helper's automatic first prompt.
        // Never let an old journal override the answer to a manual permission request.
        if journal.lastCheck != status.lastCheck, let granted = journal.notificationsAllowed,
           let previous = permission, granted != (previous == .allowed), pendingPermission == nil {
            permission = granted ? .allowed : nil
        }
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
        do {
            let options = NSWorkspace.OpenConfiguration()
            options.activates = false
            _ = try await NSWorkspace.shared.openApplication(at: helperURL, configuration: options)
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

extension MonitorController {
    func refreshPermission(userInitiated: Bool = false) {
        guard pendingPermission == nil, !processing else { return }
        let mayStart = userInitiated || returningFromSettings
        returningFromSettings = false
        sendPermissionRequest(.inspect, userInitiated: mayStart)
    }

    func authorizeNotifications() {
        guard pendingPermission == nil, !processing else { return }
        if permission?.opensSettings == true {
            openNotificationSettings()
        } else {
            sendPermissionRequest(.authorize, userInitiated: true)
        }
    }

    func openNotificationSettings() {
        if pendingPermission?.action == .inspect { finishPermissionRequest() }
        let pane = "x-apple.systempreferences:com.apple.Notifications-Settings.extension"
        for path in [pane + "?id=" + Self.bundleID, pane] {
            if let url = URL(string: path), NSWorkspace.shared.open(url) {
                returningFromSettings = true
                permissionIssue = nil
                return
            }
        }
        permissionIssue = "请前往「系统设置 → 通知 → Finance Board 价格提醒」，打开「允许通知」。"
    }

    private func sendPermissionRequest(_ action: PermissionRequest.Action, userInitiated: Bool) {
        let request = PermissionRequest(action)
        let route = request.route(running: !NSRunningApplication.runningApplications(withBundleIdentifier: Self.bundleID).isEmpty,
                                  userInitiated: userInitiated)
        guard route != .skip else { return }
        permissionIssue = nil
        pendingPermission = request
        permissionTimeout = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(action == .authorize ? 90 : 4)) }
            catch { return }
            guard let self, self.pendingPermission == request else { return }
            self.finishPermissionRequest()
            self.permissionIssue = "助手未回应。请在系统通知设置中允许「Finance Board 价格提醒」，返回后点「立即检查」。"
        }
        if route == .existingHelper {
            DistributedNotificationCenter.default().postNotificationName(
                request.signal, object: request.id.uuidString, userInfo: nil, deliverImmediately: true)
            return
        }
        // Only user interaction reaches this branch. Never launch the main app
        // or create a second monitor instance to resolve an unanswered signal.
        Task {
            do {
                guard Bundle(url: helperURL)?.bundleIdentifier == Self.bundleID else {
                    throw BoardError("找不到内置价格提醒助手。")
                }
                let options = NSWorkspace.OpenConfiguration()
                options.activates = false
                options.createsNewApplicationInstance = false
                options.arguments = request.arguments
                _ = try await NSWorkspace.shared.openApplication(at: helperURL, configuration: options)
            } catch {
                guard pendingPermission == request else { return }
                finishPermissionRequest()
                permissionIssue = "无法打开价格提醒助手。请确认使用了完整的 FinanceBoard.app。"
            }
        }
    }

    private func finishPermissionRequest() {
        permissionTimeout?.cancel()
        permissionTimeout = nil
        pendingPermission = nil
    }

    @objc private func permissionReply(_ note: Notification) {
        guard let pendingPermission, let state = pendingPermission.result(note) else { return }
        finishPermissionRequest()
        permission = state
        let prompted = note.userInfo?["prompted"] as? Bool ?? false
        if pendingPermission.shouldOpenSettings(for: state, prompted: prompted) {
            openNotificationSettings()
        } else if state == .unavailable {
            permissionIssue = "无法读取系统通知权限，请重试或打开通知设置。"
        }
    }
}

import AppKit
import UserNotifications

@main
struct MonitorApp {
    @MainActor
    static func main() {
        let app = NSApplication.shared
        let delegate = MonitorDelegate()
        app.setActivationPolicy(.accessory)
        app.delegate = delegate
        withExtendedLifetime(delegate) { app.run() }
    }
}

@MainActor
final class MonitorDelegate: NSObject, NSApplicationDelegate, UNUserNotificationCenterDelegate {
    private lazy var item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
    private let center = UNUserNotificationCenter.current()
    private var authorizationTask: Task<NotificationPermission, Never>?
    private var timer: Timer?
    private var polling = false
    private var queuedRefresh = false
    private var sleeping = false
    private var engine: MonitorEngine?
    private var failure: String?

    func applicationDidFinishLaunching(_ notification: Notification) {
        // An explicit request can run with monitoring off. Do not create a menu,
        // start a timer, open the dashboard or touch rules in this mode.
        let arguments = Array(CommandLine.arguments.dropFirst())
        if let action = arguments.first, PermissionRequest.Action(rawValue: action) != nil {
            guard let request = PermissionRequest(arguments: arguments) else {
                NSApp.terminate(nil)
                return
            }
            Task {
                await answer(request)
                NSApp.terminate(nil)
            }
            return
        }
        guard MonitorStore.settings().enabled else {
            NSApp.terminate(nil)
            return
        }
        item.button?.image = NSImage(systemSymbolName: "chart.line.uptrend.xyaxis", accessibilityDescription: "持仓提醒")
        center.delegate = self
        do {
            engine = MonitorEngine(status: try MonitorStore.loadJournal())
        } catch {
            failure = "无法读取提醒记录，监控已暂停"
        }
        let signals = DistributedNotificationCenter.default()
        for name in [PermissionRequest.inspectSignal, PermissionRequest.authorizeSignal] {
            signals.addObserver(self, selector: #selector(permissionRequest(_:)), name: name, object: nil)
        }
        signals.addObserver(self, selector: #selector(configure), name: MonitorStore.settingsChanged, object: nil)
        signals.addObserver(self, selector: #selector(requestCheck), name: MonitorStore.checkRequested, object: nil)
        let workspace = NSWorkspace.shared.notificationCenter
        workspace.addObserver(self, selector: #selector(wake), name: NSWorkspace.didWakeNotification, object: nil)
        workspace.addObserver(self, selector: #selector(willSleep), name: NSWorkspace.willSleepNotification, object: nil)
        updateMenu()
        configure()
    }

    @objc private func permissionRequest(_ note: Notification) {
        guard let request = PermissionRequest(signal: note) else { return }
        Task { await answer(request) }
    }

    private func readPermission() async -> NotificationPermission {
        switch await center.notificationSettings().authorizationStatus {
        case .authorized, .provisional: return .allowed
        case .denied: return .denied
        case .notDetermined: return .notDetermined
        default: return .unavailable
        }
    }

    private func permission(ask: Bool) async -> (state: NotificationPermission, prompted: Bool) {
        let current = await readPermission()
        guard ask, current == .notDetermined else { return (current, false) }
        if let authorizationTask { return (await authorizationTask.value, true) }
        let task = Task<NotificationPermission, Never> {
            do {
                _ = try await center.requestAuthorization(options: [.alert, .sound])
                return await readPermission()
            } catch { return .unavailable }
        }
        authorizationTask = task
        let result = await task.value
        authorizationTask = nil
        return (result, true)
    }

    private func answer(_ request: PermissionRequest) async {
        let result = await permission(ask: request.action == .authorize)
        DistributedNotificationCenter.default().postNotificationName(
            PermissionRequest.replySignal, object: request.id.uuidString,
            userInfo: ["state": result.state.rawValue, "prompted": result.prompted], deliverImmediately: true)
    }

    @objc private func willSleep() { sleeping = true }
    @objc private func wake() {
        sleeping = false
        requestCheck()
    }

    @objc private func configure() {
        timer?.invalidate()
        let settings = MonitorStore.settings()
        guard settings.enabled else {
            NSApp.terminate(nil)
            return
        }
        let interval = TimeInterval(settings.effectiveInterval * 60)
        let t = Timer(timeInterval: interval, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.requestCheck() }
        }
        t.tolerance = min(15, interval / 10)
        RunLoop.main.add(t, forMode: .common)
        timer = t
        requestCheck()
    }

    @objc private func requestCheck() {
        guard !sleeping, failure == nil else { return }
        if polling {
            queuedRefresh = true
            return
        }
        polling = true
        updateMenu()
        Task {
            await poll()
            polling = false
            updateMenu()
            if queuedRefresh {
                queuedRefresh = false
                requestCheck()
            }
        }
    }

    private func poll() async {
        let saved = MonitorStore.settings()
        guard saved.enabled else {
            NSApp.terminate(nil)
            return
        }
        guard var current = engine else { return }
        current.status.recoverLegacy(saved.rules)
        let origin = saved.sharedLedger?.isLocal == true ? "本地账本" : "共享账本"
        var settings = saved
        if let connection = saved.sharedLedger {
            do {
                let shared = try await AlertAPI.load(connection)
                guard saved == MonitorStore.settings(), !sleeping else { return }
                current.status.observeShared(shared, at: Date())
                settings.rules += shared
            } catch {
                guard saved == MonitorStore.settings(), !sleeping else { return }
                // Never execute remote rules from a cache after a failed refresh.
                current.status.sharedError = "\(origin)规则读取失败，本轮只检查独立规则。"
            }
        } else {
            current.status.sharedError = nil
            current.status.sharedSyncedAt = nil
            current.status.sharedRules = []
        }
        let rules = current.activeRules(in: settings)
        let permissionState = await permission(ask: !rules.isEmpty).state
        guard saved == MonitorStore.settings(), !sleeping else { return }
        current.status.notificationsAllowed = permissionState == .allowed
        if rules.isEmpty {
            current.record([:], settings: settings, now: Date())
            current.status.message = current.status.sharedError ?? "暂无待监控的有效规则"
            save(current)
            return
        }
        let quotes = await MarketQuotes.fetch(rules.map(\.asset))
        // Settings may have changed during a slow quote request.
        let allowed = await readPermission() == .allowed
        guard saved == MonitorStore.settings(), !sleeping else { return }
        let now = Date()
        current.status.notificationsAllowed = allowed
        current.record(quotes, settings: settings, now: now)
        let assets = Set(rules.map(\.asset.id))
        let fresh = quotes.filter { MarketQuotes.isFresh($0.value, now: now) && current.status.quotes[$0.key] == $0.value }
        current.status.message = allowed ? "有效报价 \(fresh.count)/\(assets.count)" : "系统通知未获许可"
        if current.status.sharedError != nil { current.status.message += " · \(origin)规则未更新" }
        guard save(current) else { return }

        var failed = 0
        var confirmed: [MonitorRule]?
        var reconfirmed = false
        for rule in rules {
            guard !sleeping, MonitorStore.settings() == saved else { return }
            guard let quote = fresh[rule.asset.id],
                  current.matches(rule, quote: quote, settings: settings, now: Date()) else { continue }
            if let project = rule.project {
                guard let connection = saved.sharedLedger, project == connection.project else { continue }
                // Recheck only when a shared rule actually matches. A remote pause,
                // edit or Docker trigger during the quote request invalidates it.
                if !reconfirmed {
                    reconfirmed = true
                    confirmed = try? await AlertAPI.load(connection)
                    guard saved == MonitorStore.settings(), !sleeping else { return }
                    if let confirmed { current.status.observeShared(confirmed, at: Date()) }
                    else { current.status.sharedError = "未能复核\(origin)规则，已跳过本轮账本通知。" }
                    guard save(current) else { return }
                }
                guard confirmed?.contains(rule) == true, MarketQuotes.isFresh(quote) else { continue }
            }
            guard allowed else {
                current.attempt(rule, quote: quote, outcome: .denied, at: Date())
                guard save(current) else { return }
                continue
            }
            let content = UNMutableNotificationContent()
            content.title = "\(rule.asset.symbol) · 价格提醒"
            let condition = rule.conditionText
            let time = quote.date.formatted(date: .abbreviated, time: .shortened)
            content.body = "\(condition)\n\(quote.price) \(rule.asset.currency) · \(quote.source) · \(time)"
            content.sound = .default
            let request = UNNotificationRequest(identifier: rule.id.uuidString, content: content, trigger: nil)
            do {
                try await center.add(request)
                let accepted = Date()
                current.attempt(rule, quote: quote, outcome: rule.project == nil ? .accepted : .writebackFailed, at: accepted)
                // Persist the local one-shot guard before touching the network.
                guard save(current) else { return }
                if let connection = saved.sharedLedger, rule.project == connection.project {
                    guard saved == MonitorStore.settings() else { return }
                    do {
                        try await AlertAPI.apply(.triggered(rule, accepted), connection: connection)
                        current.status.confirmWriteback(rule, at: accepted)
                    } catch {
                        current.status.sharedError = "系统已接受通知，\(origin)回写未确认。请核对触发历史和规则状态。"
                    }
                    guard save(current) else { return }
                }
            } catch {
                failed += 1
                current.attempt(rule, quote: quote, outcome: .failed, at: Date())
                guard save(current) else { return }
            }
        }
        if failed > 0 {
            current.status.message += "，\(failed) 条通知提交失败"
            save(current)
        }
    }

    @discardableResult
    private func save(_ current: MonitorEngine) -> Bool {
        engine = current
        do {
            try MonitorStore.saveStatus(current.status)
            return true
        } catch {
            failure = "无法保存提醒记录，监控已暂停"
            timer?.invalidate()
            return false
        }
    }

    @objc private func openDashboard() { openBoard(history: false) }
    @objc private func openHistory() { openBoard(history: true) }

    private func openBoard(history: Bool) {
        // Finance Board.app/Contents/Library/LoginItems/FinanceBoardMonitor.app
        var main = Bundle.main.bundleURL
        for _ in 0..<4 { main.deleteLastPathComponent() }
        guard main.pathExtension == "app", Bundle(url: main)?.bundleIdentifier == "dev.financeboard.mac" else {
            NSSound.beep()
            return
        }
        let config = NSWorkspace.OpenConfiguration()
        if history { config.arguments = ["--alert-history"] }
        NSWorkspace.shared.openApplication(at: main, configuration: config) { _, error in
            if history && error == nil { MonitorStore.requestHistory() }
        }
    }

    private func updateMenu() {
        let menu = NSMenu()
        func add(_ label: String, _ action: Selector? = nil) {
            let row = menu.addItem(withTitle: label, action: action, keyEquivalent: "")
            row.target = self
        }
        let status = engine?.status
        let summary = failure ?? (polling ? "正在检查…" : status?.message ?? "尚未检查")
        item.button?.toolTip = "Finance Board · \(summary)"
        add("Finance Board · \(summary)")
        if let date = status?.lastCheck {
            add("上次检查 \(date.formatted(date: .abbreviated, time: .standard))")
        }
        if let engine {
            var shown = Set<String>()
            var settings = MonitorStore.settings()
            if let source = settings.sharedLedger, engine.status.sharedError == nil {
                settings.rules += engine.status.sharedRules.filter { $0.project == source.project }
            }
            for rule in engine.activeRules(in: settings) {
                if shown.count >= 5 { break }
                guard let quote = engine.status.quotes[rule.asset.id], shown.insert(rule.asset.id).inserted else { continue }
                let stamp = quote.date.formatted(date: .abbreviated, time: .shortened)
                add("\(rule.asset.symbol)   \(quote.price) \(rule.asset.currency) · \(stamp)")
            }
        }
        menu.addItem(.separator())
        if failure == nil { add("立即检查", #selector(requestCheck)) }
        add("查看触发历史", #selector(openHistory))
        add("打开看板与提醒设置", #selector(openDashboard))
        item.menu = menu
    }

    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse,
        withCompletionHandler completionHandler: @escaping () -> Void
    ) {
        let open = response.actionIdentifier == UNNotificationDefaultActionIdentifier
        Task { @MainActor in
            if open { self.openHistory() }
            completionHandler()
        }
    }

    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter, willPresent notification: UNNotification,
        withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void
    ) {
        completionHandler([.banner, .sound, .list])
    }
}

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
    private let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
    private let center = UNUserNotificationCenter.current()
    private var timer: Timer?
    private var polling = false
    private var queuedRefresh = false
    private var sleeping = false
    private var engine: MonitorEngine?
    private var failure: String?

    func applicationDidFinishLaunching(_ notification: Notification) {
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
        signals.addObserver(self, selector: #selector(configure), name: MonitorStore.settingsChanged, object: nil)
        signals.addObserver(self, selector: #selector(requestCheck), name: MonitorStore.checkRequested, object: nil)
        let workspace = NSWorkspace.shared.notificationCenter
        workspace.addObserver(self, selector: #selector(wake), name: NSWorkspace.didWakeNotification, object: nil)
        workspace.addObserver(self, selector: #selector(willSleep), name: NSWorkspace.willSleepNotification, object: nil)
        updateMenu()
        configure()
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
        let settings = MonitorStore.settings()
        guard settings.enabled else {
            NSApp.terminate(nil)
            return
        }
        guard var current = engine else { return }
        let rules = current.activeRules(in: settings)
        if rules.isEmpty {
            current.record([:], settings: settings, now: Date())
            current.status.message = "暂无待监控的有效规则"
            save(current)
            return
        }
        let auth = await center.notificationSettings().authorizationStatus
        if auth == .notDetermined {
            _ = try? await center.requestAuthorization(options: [.alert, .sound])
        }
        let permission = await center.notificationSettings().authorizationStatus
        let allowed = permission == .authorized || permission == .provisional
        guard settings == MonitorStore.settings(), !sleeping else { return }
        let quotes = await MarketQuotes.fetch(rules.map(\.asset))
        guard settings == MonitorStore.settings(), !sleeping else { return }
        let now = Date()
        current.status.notificationsAllowed = allowed
        current.record(quotes, settings: settings, now: now)
        let assets = Set(rules.map(\.asset.id))
        let fresh = quotes.filter { MarketQuotes.isFresh($0.value, now: now) && current.status.quotes[$0.key] == $0.value }
        current.status.message = allowed ? "有效报价 \(fresh.count)/\(assets.count)" : "系统通知未获许可"
        guard save(current), allowed else { return }

        var failed = 0
        for rule in rules {
            guard !sleeping, MonitorStore.settings() == settings else { return }
            guard let quote = fresh[rule.asset.id],
                  current.matches(rule, quote: quote, settings: settings, now: Date()) else { continue }
            let content = UNMutableNotificationContent()
            content.title = "\(rule.asset.symbol) · 价格提醒"
            let condition = rule.kind.isPercentage
                ? "\(rule.windowMinutes) 分钟\(rule.kind.title) \(rule.threshold)%"
                : "\(rule.kind.title) \(rule.threshold)"
            let time = quote.date.formatted(date: .abbreviated, time: .shortened)
            content.body = "\(condition)\n\(quote.price) \(rule.asset.currency) · \(quote.source) · \(time)"
            content.sound = .default
            let request = UNNotificationRequest(identifier: rule.id.uuidString, content: content, trigger: nil)
            do {
                try await center.add(request)
                current.accepted(rule, quote: quote, at: Date())
                guard save(current) else { return }
            } catch {
                failed += 1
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

    @objc private func openDashboard() {
        // Finance Board.app/Contents/Library/LoginItems/FinanceBoardMonitor.app
        var main = Bundle.main.bundleURL
        for _ in 0..<4 { main.deleteLastPathComponent() }
        guard main.pathExtension == "app", Bundle(url: main)?.bundleIdentifier == "dev.financeboard.mac" else {
            NSSound.beep()
            return
        }
        NSWorkspace.shared.openApplication(at: main, configuration: .init(), completionHandler: nil)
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
            for rule in engine.activeRules(in: MonitorStore.settings()) {
                if shown.count >= 5 { break }
                guard let quote = engine.status.quotes[rule.asset.id], shown.insert(rule.asset.id).inserted else { continue }
                let stamp = quote.date.formatted(date: .abbreviated, time: .shortened)
                add("\(rule.asset.symbol)   \(quote.price) \(rule.asset.currency) · \(stamp)")
            }
        }
        menu.addItem(.separator())
        if failure == nil { add("立即检查", #selector(requestCheck)) }
        add("打开看板与提醒设置", #selector(openDashboard))
        item.menu = menu
    }

    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter, willPresent notification: UNNotification,
        withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void
    ) {
        completionHandler([.banner, .sound, .list])
    }
}

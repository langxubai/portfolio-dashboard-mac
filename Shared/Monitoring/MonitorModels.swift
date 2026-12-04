import Foundation

struct MarketAsset: Identifiable, Codable, Hashable {
    let id: String
    let symbol: String
    let assetType: String
    let currency: String
}

struct MarketQuote: Codable, Equatable {
    let price: Decimal
    let date: Date
    let source: String
}

enum MonitorKind: String, Codable, CaseIterable, Identifiable {
    case priceAbove, priceBelow, percentUp, percentDown, amountUp, amountDown, unsupported

    var id: String { rawValue }
    var isPercentage: Bool { self == .percentUp || self == .percentDown }
    var isWindowed: Bool { isPercentage || self == .amountUp || self == .amountDown }
    var title: String {
        switch self {
        case .priceAbove: return "价格达到或高于"
        case .priceBelow: return "价格达到或低于"
        case .percentUp: return "涨幅达到"
        case .percentDown: return "跌幅达到"
        case .amountUp: return "上涨金额达到"
        case .amountDown: return "下跌金额达到"
        case .unsupported: return "未支持的条件"
        }
    }
}

struct MonitorRule: Identifiable, Codable, Equatable {
    var id: UUID = UUID()
    var asset: MarketAsset
    var kind: MonitorKind
    var threshold: Decimal
    var windowMinutes = 60
    var cooldownMinutes = 60
    var enabled = true
    var project: String? = nil
    var remoteLastTriggered: Date? = nil
    var remoteLastTriggeredRaw: String? = nil
    var remoteFields: AlertRemoteFields? = nil
    var originalID: UUID? = nil
    var historyID: UUID { originalID ?? id }

    mutating func rearmLocal() {
        guard project == nil, !kind.isWindowed else { return }
        originalID = historyID
        id = UUID()
        enabled = true
    }

    var conditionText: String {
        guard kind != .unsupported else { return kind.title }
        let window = kind.isWindowed ? "\(windowMinutes) 分钟内" : ""
        let suffix = kind.isPercentage ? "%" : " " + asset.currency
        return window + kind.title + " " + NSDecimalNumber(decimal: threshold).stringValue + suffix
    }

    var isUsable: Bool {
        guard enabled, kind != .unsupported, threshold.isFinite, threshold > 0, MarketQuotes.supports(asset) else {
            return false
        }
        if !kind.isWindowed { return true }
        return (1...1440).contains(windowMinutes) && cooldownMinutes >= 0 && asset.assetType != "FundCN"
    }
}

struct MonitorSettings: Codable, Equatable {
    var enabled = false
    var intervalMinutes = 5
    var rules: [MonitorRule] = []
    var sharedLedger: AlertConnection? = nil

    var effectiveInterval: Int { min(60, max(1, intervalMinutes)) }
}

struct MonitorStatus: Codable {
    var lastCheck: Date?
    var message = "尚未检查"
    var lastTriggered: [UUID: Date] = [:]
    var quotes: [String: MarketQuote] = [:]
    var notificationsAllowed: Bool?
    var samples: [String: [MarketQuote]] = [:]
    var triggeredQuoteDates: [UUID: Date] = [:]
    var sharedSyncedAt: Date?
    var sharedError: String?
    // Optional storage keeps v0.3 journals (including delivery guards) decodable.
    private var storedHistory: [AlertEvent]?
    private var storedSharedRules: [MonitorRule]?
    var sharedRules: [MonitorRule] {
        get { storedSharedRules ?? [] }
        set { storedSharedRules = newValue }
    }
    var history: [AlertEvent] {
        get { storedHistory ?? [] }
        set { storedHistory = Array(newValue.sorted { $0.at > $1.at }.prefix(500)) }
    }

    /// v0.3 wrote lastTriggered only after the system accepted a request.
    /// We cannot reconstruct the exact historical quote from a later sample.
    mutating func recoverLegacy(_ rules: [MonitorRule]) {
        var events = history
        for rule in rules where rule.project == nil {
            guard let stamp = lastTriggered[rule.id], !events.contains(where: {
                $0.rule.project == nil && $0.rule.id == rule.id && $0.at == stamp &&
                    $0.outcome == .accepted
            }) else { continue }
            events.append(AlertEvent(rule: rule, at: stamp, quote: nil, baseline: nil, outcome: .accepted))
        }
        history = events
    }

    /// An observed last_triggered_at is evidence of a trigger only. It has no
    /// historical quote, baseline or evidence of delivery by another client.
    mutating func observeShared(_ rules: [MonitorRule], at date: Date) {
        // A migrated database retains the cloud IDs. Samples and one-shot
        // guards belong to the old ledger, while its archived events survive.
        if let next = rules.first?.project, sharedRules.contains(where: { $0.project != next }) {
            for old in sharedRules {
                lastTriggered[old.id] = nil
                triggeredQuoteDates[old.id] = nil
                samples[old.asset.id] = nil
                quotes[old.asset.id] = nil
            }
            sharedRules = []
        }
        let previous = Dictionary(sharedRules.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        var events = history
        for rule in rules where rule.project != nil {
            let prior = previous[rule.id].flatMap { $0.project == rule.project ? $0 : nil }
            if !rule.kind.isWindowed, rule.enabled, let prior,
               !prior.enabled || (prior.remoteLastTriggered != nil && rule.remoteLastTriggered == nil) {
                lastTriggered[rule.id] = nil
                triggeredQuoteDates[rule.id] = nil
            }
            guard let stamp = rule.remoteLastTriggered, stamp != prior?.remoteLastTriggered else { continue }
            let duplicate = events.contains {
                $0.rule.project == rule.project && $0.rule.id == rule.id &&
                    abs($0.at.timeIntervalSince(stamp)) < 0.001 &&
                    ($0.outcome == .remote || $0.outcome == .accepted || $0.outcome == .writebackFailed)
            }
            if !duplicate {
                events.append(AlertEvent(rule: rule, at: stamp, quote: nil, baseline: nil, outcome: .remote))
            }
        }
        history = events
        sharedRules = rules
        sharedSyncedAt = date
        sharedError = nil
    }
}

/// Distributed notifications contain only a signal. Always reload the local file.
enum MonitorStore {
    static let settingsChanged = Notification.Name("dev.financeboard.mac.monitor.settingsChanged")
    static let statusChanged = Notification.Name("dev.financeboard.mac.monitor.statusChanged")
    static let checkRequested = Notification.Name("dev.financeboard.mac.monitor.checkRequested")
    static let showHistory = Notification.Name("dev.financeboard.mac.monitor.showHistory")

    static func settings() -> MonitorSettings {
        load("monitor-settings.json") ?? MonitorSettings()
    }

    static func status() -> MonitorStatus {
        load("monitor-status.json") ?? MonitorStatus()
    }

    /// A damaged delivery journal must not automatically rearm one-shot alerts.
    static func loadJournal() throws -> MonitorStatus {
        let url = folder.appendingPathComponent("monitor-status.json")
        do {
            return try JSONDecoder().decode(MonitorStatus.self, from: Data(contentsOf: url))
        } catch CocoaError.fileReadNoSuchFile {
            return MonitorStatus()
        }
    }

    static func saveSettings(_ settings: MonitorSettings) throws {
        try write(settings, to: "monitor-settings.json")
        signal(settingsChanged)
    }

    static func saveStatus(_ status: MonitorStatus) throws {
        try write(status, to: "monitor-status.json")
        signal(statusChanged)
    }

    static func checkNow() { signal(checkRequested) }
    static func requestHistory() { signal(showHistory) }

    private static func signal(_ name: Notification.Name) {
        DistributedNotificationCenter.default().postNotificationName(
            name, object: nil, userInfo: nil, deliverImmediately: true
        )
    }

    static var folder: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/Finance Board Mac", isDirectory: true)
    }

    private static func load<T: Decodable>(_ name: String) -> T? {
        guard let data = try? Data(contentsOf: folder.appendingPathComponent(name)) else { return nil }
        return try? JSONDecoder().decode(T.self, from: data)
    }

    static func write<T: Encodable>(_ object: T, to name: String) throws {
        let fm = FileManager.default
        try fm.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let url = folder.appendingPathComponent(name)
        let data = try JSONEncoder().encode(object)
        try data.write(to: url, options: .atomic)
        try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }
}

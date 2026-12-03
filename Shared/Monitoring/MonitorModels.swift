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
    case priceAbove, priceBelow, percentUp, percentDown

    var id: String { rawValue }
    var isPercentage: Bool { self == .percentUp || self == .percentDown }
    var title: String {
        switch self {
        case .priceAbove: return "价格达到或高于"
        case .priceBelow: return "价格达到或低于"
        case .percentUp: return "涨幅达到"
        case .percentDown: return "跌幅达到"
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

    var isUsable: Bool {
        guard enabled, threshold.isFinite, threshold > 0, MarketQuotes.supports(asset) else {
            return false
        }
        if !kind.isPercentage { return true }
        return (1...1440).contains(windowMinutes) && cooldownMinutes >= 0 && asset.assetType != "FundCN"
    }
}

struct MonitorSettings: Codable, Equatable {
    var enabled = false
    var intervalMinutes = 5
    var rules: [MonitorRule] = []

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
}

/// Distributed notifications contain only a signal. Always reload the local file.
enum MonitorStore {
    static let settingsChanged = Notification.Name("dev.financeboard.mac.monitor.settingsChanged")
    static let statusChanged = Notification.Name("dev.financeboard.mac.monitor.statusChanged")
    static let checkRequested = Notification.Name("dev.financeboard.mac.monitor.checkRequested")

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

    private static func signal(_ name: Notification.Name) {
        DistributedNotificationCenter.default().postNotificationName(
            name, object: nil, userInfo: nil, deliverImmediately: true
        )
    }

    private static var folder: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/Finance Board Mac", isDirectory: true)
    }

    private static func load<T: Decodable>(_ name: String) -> T? {
        guard let data = try? Data(contentsOf: folder.appendingPathComponent(name)) else { return nil }
        return try? JSONDecoder().decode(T.self, from: data)
    }

    private static func write<T: Encodable>(_ object: T, to name: String) throws {
        let fm = FileManager.default
        try fm.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let url = folder.appendingPathComponent(name)
        let data = try JSONEncoder().encode(object)
        try data.write(to: url, options: .atomic)
        try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }
}

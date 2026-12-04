import Foundation

/// Preserve nullable fields as read. A nil database value must not become an
/// equality filter on the default shown in the UI.
struct AlertRemoteFields: Codable, Equatable {
    let ruleType: String
    let direction: String
    let assetId: String?
    let timeWindowMinutes: Int?
    let cooldownMinutes: Int?
    var isActive: Bool?
}

enum AlertAPIError: LocalizedError, Equatable {
    case invalid, changed, access, unavailable, invalidResponse, unknown, endpoint

    var errorDescription: String? {
        switch self {
        case .invalid: return "请核对提醒标的、条件与时间。共享规则的阈值须为正数，最多 14 位整数、4 位小数。"
        case .changed: return "共享提醒已被修改、触发或移除。请刷新后核对状态。"
        case .access: return "共享提醒访问受限，请核对当前账本的提醒权限。"
        case .unavailable: return "无法同步共享提醒，请检查网络和账本连接。"
        case .invalidResponse: return "共享提醒返回格式异常，请检查提醒表和资产关联。"
        case .unknown: return "无法确认共享提醒是否已保存，请先刷新规则，避免重复操作。"
        case .endpoint: return "提醒与当前账本不匹配，请重新连接并核对数据源。"
        }
    }
}

struct AlertAPI {
    private let reader: LedgerReader
    private let project: String

    init(config: DatabaseConfig, session: URLSession) throws {
        let url = config.baseURL
        guard let host = url.host?.lowercased(),
              host.range(of: #"^[a-z0-9-]+\.supabase\.co$"#, options: .regularExpression) != nil,
              url.port == nil || url.port == 443,
              let reader = try? LedgerReader(config: config, session: session) else { throw AlertAPIError.endpoint }
        self.reader = reader
        project = host
    }

    private static func client(_ connection: AlertConnection) throws -> AlertAPI {
        let config = try connection.config()
        guard config.baseURL.host?.lowercased() == connection.project.lowercased() else { throw AlertAPIError.endpoint }
        let settings = URLSessionConfiguration.ephemeral
        settings.urlCache = nil
        settings.httpCookieStorage = nil
        settings.urlCredentialStorage = nil
        settings.timeoutIntervalForResource = 30
        return try AlertAPI(config: config, session: URLSession(configuration: settings))
    }

    static func load(_ connection: AlertConnection) async throws -> [MonitorRule] {
        if connection.isLocal {
            let database = try LocalDatabase()
            return try database.transaction { try database.alertRules() }
        }
        let api = try client(connection)
        defer { api.reader.session.invalidateAndCancel() }
        return try await api.load()
    }

    static func apply(_ change: AlertChange, connection: AlertConnection) async throws {
        if connection.isLocal {
            guard change.rule.project == "local" else { throw AlertAPIError.endpoint }
            return try LocalDatabase().applyAlert(change)
        }
        let api = try client(connection)
        defer { api.reader.session.invalidateAndCancel() }
        try await api.apply(change)
    }

    struct Row: Decodable, Identifiable {
        let id: String
        let assetId: String?
        let ruleType, direction: String
        let targetValue: Decimal
        let timeWindowMinutes, cooldownMinutes: Int?
        let isActive: Bool?
        let lastTriggeredAt: String?
        let assets: MarketAsset?

        func rule(project: String) throws -> MonitorRule {
            guard let uuid = UUID(uuidString: id) else { throw AlertAPIError.invalidResponse }
            let asset = assets.flatMap { $0.id == assetId ? $0 : nil }
                ?? MarketAsset(id: assetId ?? "missing-" + id, symbol: "资产缺失", assetType: "Unknown", currency: "")
            let kind: MonitorKind
            switch (ruleType, direction) {
            case ("TARGET_PRICE", "UP"): kind = .priceAbove
            case ("TARGET_PRICE", "DOWN"): kind = .priceBelow
            case ("CHANGE_PERCENT", "UP"): kind = .percentUp
            case ("CHANGE_PERCENT", "DOWN"): kind = .percentDown
            case ("CHANGE_ABS", "UP"): kind = .amountUp
            case ("CHANGE_ABS", "DOWN"): kind = .amountDown
            default: kind = .unsupported
            }
            let last = LedgerDates.parse(lastTriggeredAt)
            if lastTriggeredAt != nil, last == nil { throw AlertAPIError.invalidResponse }
            var rule = MonitorRule(id: uuid, asset: asset, kind: kind, threshold: targetValue,
                                   windowMinutes: timeWindowMinutes ?? (kind.isWindowed ? 0 : 60),
                                   cooldownMinutes: cooldownMinutes ?? 1440, enabled: isActive == true)
            rule.project = project
            rule.remoteLastTriggered = last
            rule.remoteLastTriggeredRaw = lastTriggeredAt
            rule.remoteFields = AlertRemoteFields(ruleType: ruleType, direction: direction, assetId: assetId,
                                                  timeWindowMinutes: timeWindowMinutes,
                                                  cooldownMinutes: cooldownMinutes, isActive: isActive)
            return rule
        }
    }

    func load() async throws -> [MonitorRule] {
        // PostgREST embeds the to-one relationship as an optional object.
        // Keep inactive rules in the same query so their last trigger stays visible.
        do {
            let rows: [Row] = try await reader.read(
                "alert_rules",
                fields: "id,asset_id,rule_type,direction,target_value,time_window_minutes,cooldown_minutes,is_active,last_triggered_at,assets(id,symbol,asset_type,currency)"
            )
            return try rows.map { try $0.rule(project: project) }
        } catch LedgerIssue.access { throw AlertAPIError.access }
        catch LedgerIssue.changed { throw AlertAPIError.changed }
        catch LedgerIssue.offline { throw AlertAPIError.unavailable }
        catch is CancellationError { throw CancellationError() }
        catch { throw AlertAPIError.invalidResponse }
    }

    func apply(_ change: AlertChange) async throws {
        let (request, id) = try makeRequest(change)
        try Task.checkCancellation()
        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await reader.session.data(for: request, delegate: RedirectBlocker())
        } catch { throw AlertAPIError.unknown }
        guard let http = response as? HTTPURLResponse else { throw AlertAPIError.unknown }
        switch http.statusCode {
        case 200..<300: break
        case 401, 403: throw AlertAPIError.access
        case 409:
            // On a lost response, a retry can collide with the UUID already inserted.
            // Never upsert, as another client could have changed or fired that rule.
            if case .create(let original) = change,
               let existing = try await load().first(where: { $0.id == id }),
               existing.asset.id.lowercased() == original.asset.id.lowercased(),
               existing.kind == original.kind, existing.threshold == original.threshold,
               existing.cooldownMinutes == original.cooldownMinutes,
               !original.kind.isWindowed || existing.windowMinutes == original.windowMinutes,
               existing.enabled == original.enabled, existing.remoteLastTriggered == nil {
                return
            }
            throw AlertAPIError.changed
        case 408, 429, 500...599: throw AlertAPIError.unknown
        case 400..<500: throw AlertAPIError.invalid
        default: throw AlertAPIError.unknown
        }
        struct Receipt: Decodable { let id: UUID }
        guard let rows = try? JSONDecoder().decode([Receipt].self, from: data) else { throw AlertAPIError.unknown }
        if rows.isEmpty, request.httpMethod != "POST" { throw AlertAPIError.changed }
        guard rows.count == 1, rows[0].id == id else { throw AlertAPIError.unknown }
    }

    private static func stamp(_ date: Date) -> String {
        Date.ISO8601FormatStyle(includingFractionalSeconds: true).format(date)
    }

    func makeRequest(_ change: AlertChange) throws -> (URLRequest, UUID) {
        let rule: MonitorRule
        let method: String
        let body: Data?
        let encoder = JSONEncoder()
        switch change {
        case .create(let item):
            rule = item
            method = "POST"
            var value = item.threshold, rounded: Decimal = 0
            NSDecimalRound(&rounded, &value, 4, .plain)
            guard UUID(uuidString: item.asset.id) != nil, value.isFinite, value > 0, value == rounded,
                  value < 100_000_000_000_000, item.kind != .unsupported,
                  !item.kind.isWindowed || (1...1440).contains(item.windowMinutes),
                  (0...Int(Int32.max)).contains(item.cooldownMinutes) else { throw AlertAPIError.invalid }
            struct Insert: Encodable {
                let id, asset_id, rule_type, direction: String
                let target_value: Decimal
                let time_window_minutes: Int?
                let cooldown_minutes: Int
                let is_active: Bool
            }
            let type = item.kind.isPercentage ? "CHANGE_PERCENT" : item.kind.isWindowed ? "CHANGE_ABS" : "TARGET_PRICE"
            let up = [.priceAbove, .amountUp, .percentUp].contains(item.kind)
            body = try encoder.encode(Insert(id: rule.id.uuidString.lowercased(), asset_id: rule.asset.id,
                                             rule_type: type, direction: up ? "UP" : "DOWN", target_value: value,
                                             time_window_minutes: item.kind.isWindowed ? item.windowMinutes : nil,
                                             cooldown_minutes: item.cooldownMinutes, is_active: item.enabled))
        case .setEnabled(let item, let enabled):
            rule = item
            method = "PATCH"
            var fields: [String: Any] = ["is_active": enabled]
            if enabled && !item.kind.isWindowed && item.kind != .unsupported {
                fields["last_triggered_at"] = NSNull()
            }
            body = try JSONSerialization.data(withJSONObject: fields)
        case .remove(let item):
            rule = item
            method = "DELETE"
            body = nil
        case .triggered(let item, let date):
            rule = item
            method = "PATCH"
            guard item.isUsable, date.timeIntervalSince1970.isFinite,
                  date > (item.remoteLastTriggered ?? .distantPast) else { throw AlertAPIError.invalid }
            var fields: [String: Any] = ["last_triggered_at": Self.stamp(date)]
            if !item.kind.isWindowed { fields["is_active"] = false }
            body = try JSONSerialization.data(withJSONObject: fields)
        }
        guard rule.project?.lowercased() == project else { throw AlertAPIError.endpoint }
        var query = [URLQueryItem(name: "select", value: "id")]
        if method != "POST" {
            // Compare every original column, including microseconds on Docker timestamps.
            // Empty receipts indicate a lost race. Never retry a mutation without filters.
            guard let old = rule.remoteFields else { throw AlertAPIError.changed }
            func filter(_ name: String, _ value: String?) {
                query.append(.init(name: name, value: value.map { "eq." + $0 } ?? "is.null"))
            }
            filter("id", rule.id.uuidString.lowercased())
            filter("asset_id", old.assetId)
            filter("rule_type", old.ruleType)
            filter("direction", old.direction)
            filter("target_value", NSDecimalNumber(decimal: rule.threshold).stringValue)
            filter("time_window_minutes", old.timeWindowMinutes.map(String.init))
            filter("cooldown_minutes", old.cooldownMinutes.map(String.init))
            filter("is_active", old.isActive.map(String.init))
            filter("last_triggered_at", rule.remoteLastTriggeredRaw ?? rule.remoteLastTriggered.map(Self.stamp))
        }
        let base = reader.config.baseURL.appending(path: "rest/v1/alert_rules")
        guard var components = URLComponents(url: base, resolvingAgainstBaseURL: false) else { throw AlertAPIError.endpoint }
        components.queryItems = query
        components.percentEncodedQuery = components.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B")
        guard let url = components.url else { throw AlertAPIError.endpoint }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 15)
        request.httpMethod = method
        request.httpBody = body
        request.setValue("return=representation", forHTTPHeaderField: "Prefer")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue(reader.config.key, forHTTPHeaderField: "apikey")
        if !reader.config.key.hasPrefix("sb_") {
            request.setValue("Bearer \(reader.config.key)", forHTTPHeaderField: "Authorization")
        }
        return (request, rule.id)
    }
}

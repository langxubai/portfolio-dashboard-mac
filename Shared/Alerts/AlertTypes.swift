import Foundation

/// Persist only the location selected by the user and the project it was read from.
/// Opening the same file after it has changed projects must not reroute a write.
struct AlertConnection: Codable, Equatable {
    let path: String
    let project: String

    static var local: Self { Self(path: LocalDatabase.location.path, project: "local") }
    var isLocal: Bool { self == Self.local }

    func config() throws -> DatabaseConfig {
        guard path.hasPrefix("/"),
              let fields = try? LocalSettings.values(at: URL(fileURLWithPath: path),
                  selecting: ["SUPABASE_URL", "SUPABASE_KEY", "SUPABASE_SERVICE_KEY"]),
              let root = fields["SUPABASE_URL"], let url = URL(string: root),
              url.host?.lowercased() == project, url.scheme?.lowercased() == "https",
              project.range(of: #"^[a-z0-9-]+\.supabase\.co$"#, options: .regularExpression) != nil,
              url.port == nil || url.port == 443, url.user == nil, url.password == nil,
              url.query == nil, url.fragment == nil, ["", "/"].contains(url.path),
              let key = fields["SUPABASE_SERVICE_KEY"] ?? fields["SUPABASE_KEY"],
              !key.isEmpty, !key.contains(where: \.isWhitespace) else { throw LedgerIssue.invalidConfig }
        return DatabaseConfig(baseURL: url, key: key)
    }
}

enum AlertChange: Codable {
    case create(MonitorRule)
    case setEnabled(MonitorRule, Bool)
    case remove(MonitorRule)
    case triggered(MonitorRule, Date)

    var rule: MonitorRule {
        switch self {
        case .create(let item), .remove(let item), .setEnabled(let item, _), .triggered(let item, _):
            return item
        }
    }
}

enum AlertOutcome: String, Codable, CaseIterable, Hashable {
    case accepted, failed, denied, remote, writebackFailed

    var title: String {
        switch self {
        case .accepted: return "已提交系统通知"
        case .failed: return "通知提交失败"
        case .denied: return "通知未获授权"
        case .remote: return "共享账本已触发 · 送达未知"
        case .writebackFailed: return "已提交通知 · 回写未确认"
        }
    }
}

struct AlertEvent: Identifiable, Codable, Equatable {
    var id: UUID = UUID()
    let rule: MonitorRule
    let at: Date
    let quote: MarketQuote?
    let baseline: MarketQuote?
    var outcome: AlertOutcome
}

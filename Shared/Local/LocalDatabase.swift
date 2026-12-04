import Foundation
import SQLite3

struct LocalFailure: LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}

/// The only identifiers allowed through the file transfer boundary. Money stays
/// decimal text so SQLite never rounds values through a binary floating point.
struct LocalTable: Identifiable {
    let name: String
    let title: String
    let columns: [String]
    let optional: Set<String>
    let defaults: [String: String]
    var id: String { name }
    var key: String { columns[0] }

    private init(_ name: String, _ title: String, _ fields: String, _ defaults: [String: String] = [:]) {
        self.name = name
        self.title = title
        self.defaults = defaults
        let parts = fields.split(separator: " ").map(String.init)
        columns = parts.map { $0.replacingOccurrences(of: "?", with: "") }
        optional = Set(parts.filter { $0.hasSuffix("?") }.map { String($0.dropLast()) })
    }

    static let all: [Self] = [
        .init("accounts", "账户", "id name currency created_at"),
        .init("assets", "资产", "id symbol name asset_type created_at currency", ["currency":"CNY"]),
        .init("transactions", "交易流水", "id account_id? asset_id? trade_type price quantity trade_time created_at"),
        .init("alert_rules", "价格提醒", "id asset_id? rule_type direction target_value time_window_minutes? is_active? cooldown_minutes? last_triggered_at? created_at",
              ["is_active":"true", "cooldown_minutes":"1440"]),
        .init("custom_asset_prices", "自定义价格", "id asset_id? price recorded_at"),
        .init("market_asset_snapshots", "行情快照", "asset_id symbol source current_price? previous_close? quote_status quote_error? quote_attempted_at? quote_fetched_at? history history_status history_error? history_attempted_at? history_fetched_at? updated_at quote_as_of? quote_kind? quote_fallback_reason? history_source?",
              ["history":"{}", "history_status":"pending", "quote_status":"pending"]),
        .init("market_fx_snapshots", "汇率快照", "pair target_currency base_currency rate? source status error? attempted_at? fetched_at? updated_at as_of? kind?",
              ["source":"yfinance", "status":"pending"])
    ]

    var createSQL: String {
        var specs = columns.map { field -> String in
            var spec = field + " TEXT"
            if !optional.contains(field) { spec += " NOT NULL" }
            if field == key { spec += " PRIMARY KEY" }
            if let value = defaults[field] { spec += " DEFAULT '\(value)'" }
            if ["created_at", "recorded_at", "updated_at"].contains(field) {
                spec += " DEFAULT (strftime('%Y-%m-%dT%H:%M:%fZ','now'))"
            }
            if field == "account_id" { spec += " REFERENCES accounts(id)" }
            if field == "asset_id" { spec += " REFERENCES assets(id)" }
            if name == "assets" && field == "symbol" { spec += " UNIQUE" }
            return spec
        }
        if name == "market_fx_snapshots" { specs.append("UNIQUE(target_currency,base_currency)") }
        return "CREATE TABLE IF NOT EXISTS \(name) (\(specs.joined(separator: ",")))"
    }
}

final class LocalDatabase {
    static var location: URL { MonitorStore.folder.appendingPathComponent("ledger.sqlite3") }
    static func stamp(_ date: Date) -> String { Date.ISO8601FormatStyle(includingFractionalSeconds: true).format(date) }
    private let db: OpaquePointer
    private static let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

    init(url: URL = LocalDatabase.location) throws {
        let fm = FileManager.default
        let folder = url.deletingLastPathComponent()
        try fm.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        if url == Self.location {
            guard (try folder.resourceValues(forKeys: [.isSymbolicLinkKey])).isSymbolicLink != true else {
                throw LocalFailure("本地数据目录不能是替身或符号链接。")
            }
            try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: folder.path)
        }
        var handle: OpaquePointer?
        let flags = SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX | SQLITE_OPEN_NOFOLLOW
        // Resolve the system's /var -> /private/var alias, never the database itself.
        guard let resolved = realpath(folder.path, nil) else { throw LocalFailure("无法找到本地数据目录。") }
        defer { free(resolved) }
        let file = String(cString: resolved) + "/" + url.lastPathComponent
        guard sqlite3_open_v2(file, &handle, flags, nil) == SQLITE_OK, let handle else {
            sqlite3_close(handle)
            throw LocalFailure("无法打开本地账本，请检查数据目录的读写权限。")
        }
        db = handle
        try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        sqlite3_busy_timeout(db, 5000)
        try execute("PRAGMA foreign_keys=ON")
        try execute("PRAGMA temp_store=MEMORY")
        try execute("PRAGMA trusted_schema=OFF")
        let version = try query("PRAGMA user_version").first?["user_version"]
        guard version == "0" || version == "1" else {
            throw LocalFailure("账本来自更新版本，请升级应用后再打开。")
        }
        if version == "0" {
            try transaction {
                for table in LocalTable.all { try execute(table.createSQL) }
                try execute("CREATE INDEX IF NOT EXISTS trades_by_account ON transactions(account_id)")
                try execute("CREATE INDEX IF NOT EXISTS trades_by_asset ON transactions(asset_id)")
                try execute("PRAGMA user_version=1")
            }
        }
    }
    deinit { sqlite3_close(db) }

    private func failure() -> LocalFailure {
        switch sqlite3_errcode(db) {
        case SQLITE_BUSY, SQLITE_LOCKED: return LocalFailure("账本正在被使用，请稍后重试。")
        case SQLITE_CONSTRAINT: return LocalFailure("编号、代码或币种组合重复，或缺少关联的账户、资产或必填字段。")
        case SQLITE_FULL: return LocalFailure("磁盘空间不足，未能保存本地账本。")
        default: return LocalFailure("无法读写本地账本，请检查文件、可用空间和目录权限。")
        }
    }

    func query(_ sql: String, _ values: [String?] = []) throws -> [[String:String]] {
        var handle: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &handle, nil) == SQLITE_OK, let statement = handle else { throw failure() }
        defer { sqlite3_finalize(statement) }
        guard sqlite3_bind_parameter_count(statement) == values.count else { throw LocalFailure("账本字段数量不一致。") }
        for (index, value) in values.enumerated() {
            let i = Int32(index + 1)
            let code: Int32
            if let value {
                guard !value.utf8.contains(0) else { throw LocalFailure("字段包含无效的空字符。") }
                code = sqlite3_bind_text(statement, i, value, -1, Self.transient)
            } else { code = sqlite3_bind_null(statement, i) }
            guard code == SQLITE_OK else { throw failure() }
        }
        var list = [[String:String]]()
        while true {
            switch sqlite3_step(statement) {
            case SQLITE_DONE: return list
            case SQLITE_ROW:
                var row = [String:String]()
                for i in 0..<sqlite3_column_count(statement) where sqlite3_column_type(statement, i) != SQLITE_NULL {
                    guard let bytes = sqlite3_column_text(statement, i),
                          let text = String(bytes: UnsafeBufferPointer(start: bytes, count: Int(sqlite3_column_bytes(statement, i))), encoding: .utf8) else {
                        throw LocalFailure("账本中的文字编码无效。")
                    }
                    row[String(cString: sqlite3_column_name(statement, i))] = text
                }
                list.append(row)
            default: throw failure()
            }
        }
    }

    func rows(_ table: String) throws -> [[String:String]] {
        guard let meta = LocalTable.all.first(where: { $0.name == table }) else { throw LocalFailure("无法识别这张表。") }
        return try query("SELECT * FROM \(meta.name) ORDER BY \(meta.key)")
    }

    func execute(_ sql: String, _ values: [String?] = []) throws { _ = try query(sql, values) }

    func transaction<T>(_ body: () throws -> T) throws -> T {
        try execute("BEGIN IMMEDIATE")
        do {
            let result = try body()
            try execute("COMMIT")
            return result
        } catch {
            try? execute("ROLLBACK")
            throw error
        }
    }
}

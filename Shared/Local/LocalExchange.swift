import Foundation

struct ImportSummary: Equatable {
    var added = [String:Int]()
    var skipped = [String:Int]()
    var count: Int { added.values.reduce(0, +) }
}

struct ImportPlan {
    let batches: [TableBatch]
    let summary: ImportSummary
}

extension LocalDatabase {
    func preview(_ batches: [TableBatch]) throws -> ImportPlan {
        // Exercise exactly the same constraints as commit, then discard the
        // transaction. The confirmation uses the same parsed bytes, never a
        // second read of a file that may have changed in the meantime.
        try execute("BEGIN IMMEDIATE")
        defer { try? execute("ROLLBACK") }
        return ImportPlan(batches: batches, summary: try merge(batches))
    }

    func commit(_ plan: ImportPlan) throws {
        try transaction {
            let summary = try merge(plan.batches)
            guard summary == plan.summary else { throw LocalFailure("数据已变化，请重新选择文件并预览。") }
        }
    }

    private func merge(_ batches: [TableBatch]) throws -> ImportSummary {
        guard !batches.isEmpty else { throw LocalFailure("文件里没有可导入的账本表。") }
        for batch in batches { try batch.validate() }
        var summary = ImportSummary()
        for table in LocalTable.all {
            let parts = batches.filter { $0.table == table.name }
            guard !parts.isEmpty else { continue }
            summary.added[table.name] = 0
            var rowIndex = 0
            for batch in parts {
                guard let pk = batch.columns.firstIndex(of: table.key) else {
                    throw LocalFailure("\(table.title)缺少主键 \(table.key)，请导出包含编号的原表。")
                }
                let sql = "INSERT INTO \(table.name) (\(batch.columns.joined(separator: ","))) VALUES (" +
                    Array(repeating: "?", count: batch.columns.count).joined(separator: ",") + ")"
                for row in batch.rows {
                    rowIndex += 1
                    try Task.checkCancellation()
                    do {
                        let values = try zip(batch.columns, row).map { try table.normalize($0, $1) }
                        if table.name == "transactions", let index = batch.columns.firstIndex(of: "trade_type"),
                           let type = values[index], let kind = TradeKind(rawValue: type), kind.localOnly {
                            let fields = Dictionary(uniqueKeysWithValues: zip(batch.columns, values)).compactMapValues { $0 }
                            let locale = Locale(identifier: "en_US_POSIX")
                            guard let price = Decimal(string: fields["price"] ?? "", locale: locale),
                                  let quantity = Decimal(string: fields["quantity"] ?? "", locale: locale),
                                  kind.validPositionEntry(price: price, quantity: quantity) else {
                                throw LocalFailure("到账份额须大于零。份额分红和免费获赠的单价须为零，红利再投的单价须大于零。")
                            }
                        }
                        guard let id = values[pk], !id.isEmpty else { throw LocalFailure("缺少主键。") }
                        let query = "SELECT * FROM \(table.name) WHERE \(table.key)=?"
                        if let existing = try self.query(query, [id]).first {
                            guard zip(batch.columns, values).allSatisfy({ existing[$0] == $1 }) else {
                                throw LocalFailure("相同编号已有不同内容。请核对文件，本批次不会覆盖原数据。")
                            }
                            summary.skipped[table.name, default: 0] += 1
                        } else {
                            try execute(sql, values)
                            summary.added[table.name, default: 0] += 1
                        }
                    } catch let issue as LocalFailure {
                        throw LocalFailure("\(table.title)第 \(rowIndex) 条 · \(issue.message)")
                    }
                }
            }
        }
        // Reject rows the dashboard or monitor could not load after relaunch.
        _ = try ledger()
        _ = try alertRules()
        return summary
    }

    func counts() throws -> [String:Int] {
        try transaction {
            var counts = [String:Int]()
            for table in LocalTable.all {
                counts[table.name] = Int(try query("SELECT count(*) AS n FROM \(table.name)").first?["n"] ?? "")
            }
            return counts
        }
    }

    func export(_ selection: Set<String>) throws -> [TableBatch] {
        guard !selection.isEmpty, selection.isSubset(of: LocalTable.all.map(\.name)) else {
            throw LocalFailure("请至少选择一张要导出的表。")
        }
        return try transaction {
            try LocalTable.all.filter { selection.contains($0.name) }.map { table in
                let values = try rows(table.name).map { row in table.columns.map { row[$0] } }
                return TableBatch(table: table.name, columns: table.columns, rows: values)
            }
        }
    }
}

private extension LocalTable {
    func normalize(_ field: String, _ value: String?) throws -> String? {
        guard let value else {
            guard optional.contains(field) else { throw LocalFailure("缺少必填字段 \(field)。") }
            return nil
        }
        let invalid = LocalFailure("\(field) 格式不正确。")
        if optional.contains(field),
           (value.isEmpty || ["NULL", "null", "\\N"].contains(value)),
           ["account_id", "asset_id", "time_window_minutes", "cooldown_minutes", "is_active",
            "last_triggered_at", "current_price", "previous_close", "quote_attempted_at",
            "quote_fetched_at", "history_attempted_at", "history_fetched_at", "rate",
            "attempted_at", "fetched_at"].contains(field) { return nil }
        switch field {
        case "id", "asset_id", "account_id":
            guard let id = UUID(uuidString: value) else { throw invalid }
            return id.uuidString.lowercased()
        case "is_active":
            switch value.lowercased() {
            case "t", "true", "1": return "true"
            case "f", "false", "0": return "false"
            default: throw invalid
            }
        case "time_window_minutes", "cooldown_minutes":
            guard let number = Int32(value) else { throw invalid }
            return String(number)
        case "trade_type":
            guard TradeKind(rawValue: value) != nil else { throw invalid }
        case "status", "quote_status", "history_status":
            guard ["pending","ok","error"].contains(value) else { throw invalid }
        case "history":
            guard let map = try? JSONDecoder().decode([String:Decimal].self, from: Data(value.utf8)),
                  map.allSatisfy({ $0.key.count == 10 && LedgerDates.parse($0.key) != nil && $0.value.isFinite })
            else { throw invalid }
        case "price", "quantity", "target_value", "current_price", "previous_close", "rate":
            let precision: (Int, Int)
            switch field {
            case "quantity": precision = (14, TradePrecision.local.quantityDigits)
            case "rate": precision = (14, 10)
            case "current_price", "previous_close": precision = (16, 8)
            default: precision = (14, 4)
            }
            guard value.range(of: #"^[+-]?(?:[0-9]+(?:\.[0-9]*)?|\.[0-9]+)(?:[eE][+-]?[0-9]{1,3})?$"#, options: .regularExpression) != nil,
                  var number = Decimal(string: value, locale: Locale(identifier: "en_US_POSIX")), number.isFinite,
                  abs(number) < Decimal(sign: .plus, exponent: precision.0, significand: 1) else { throw invalid }
            var rounded = Decimal()
            NSDecimalRound(&rounded, &number, precision.1, .plain)
            guard rounded == number else { throw invalid }
        case "trade_time", "created_at", "recorded_at", "last_triggered_at", "quote_attempted_at",
             "quote_fetched_at", "history_attempted_at", "history_fetched_at", "updated_at", "attempted_at", "fetched_at":
            // pg_dump uses a space and +00, PostgREST normally uses T and +00:00.
            var time = value.replacingOccurrences(of: " ", with: "T")
            if time.range(of: #"[+-]\d\d$"#, options: .regularExpression) != nil { time += ":00" }
            if time.range(of: #"[+-]\d{4}$"#, options: .regularExpression) != nil { time.insert(":", at: time.index(time.endIndex, offsetBy: -2)) }
            guard time.range(of: #"^\d{4}-\d\d-\d\dT\d\d:\d\d:\d\d(?:\.\d{1,9})?(?:Z|[+-]\d\d:\d\d)$"#, options: .regularExpression) != nil,
                  LedgerDates.parse(time) != nil else { throw invalid }
            return time
        default: break
        }
        return value
    }
}

/// Publish only a complete export, never append to or truncate a user's file.
enum LocalExport {
    static func write(_ batches: [TableBatch], sql: Bool, to destination: URL) throws {
        let fm = FileManager.default
        let root = MonitorStore.folder.resolvingSymlinksInPath().standardizedFileURL.path
        let target = destination.resolvingSymlinksInPath().standardizedFileURL.path
        guard destination.isFileURL, target != root, !target.hasPrefix(root + "/"),
              !fm.fileExists(atPath: destination.path) else {
            throw LocalFailure("请选择数据目录以外的新文件名或新文件夹，已有文件不会被覆盖。")
        }
        if sql {
            let data = try LedgerTransfer.sql(batches)
            try writeNew(data, at: destination)
        } else {
            let temporary = destination.deletingLastPathComponent().appendingPathComponent(".finance-export-\(UUID().uuidString)")
            try fm.createDirectory(at: temporary, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
            defer { try? fm.removeItem(at: temporary) }
            for batch in batches {
                let data = try LedgerTransfer.csv(batch)
                try writeNew(data, at: temporary.appendingPathComponent(batch.table + ".csv"))
            }
            try fm.moveItem(at: temporary, to: destination)
        }
    }

    private static func writeNew(_ data: Data, at url: URL) throws {
        let fm = FileManager.default
        let temporary = url.deletingLastPathComponent().appendingPathComponent(".finance-\(UUID().uuidString)")
        guard fm.createFile(atPath: temporary.path, contents: nil, attributes: [.posixPermissions: 0o600]) else {
            throw LocalFailure("所选位置无法写入，请选择有权限的文件夹。")
        }
        defer { try? fm.removeItem(at: temporary) }
        let file = try FileHandle(forWritingTo: temporary)
        do {
            try file.write(contentsOf: data)
            try file.synchronize()
            try file.close()
        } catch { try? file.close(); throw error }
        try fm.moveItem(at: temporary, to: url)
    }
}

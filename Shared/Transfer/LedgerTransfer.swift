import Foundation

/// Keep monetary values and timestamps as text until the database validates
/// their destination columns. nil is SQL NULL, including an unquoted CSV blank.
struct TableBatch: Equatable {
    let table: String
    let columns: [String]
    let rows: [[String?]]

    func validate() throws {
        guard let schema = LocalTable.all.first(where: { $0.name == table }),
              !columns.isEmpty, Set(columns).count == columns.count,
              Set(columns).isSubset(of: schema.columns) else {
            throw TransferIssue("表头包含未知列或重复列，请使用完整的原始导出表头。")
        }
        guard rows.allSatisfy({ $0.count == columns.count && $0.allSatisfy { $0?.utf8.contains(0) != true } }) else {
            throw TransferIssue("\(table) 有列数不符或含空字符的行。")
        }
    }
}

struct TransferIssue: LocalizedError {
    let errorDescription: String?
    init(_ message: String) { errorDescription = message }
}

enum LedgerTransfer {
    static func parse(_ urls: [URL]) throws -> [TableBatch] {
        guard !urls.isEmpty else { throw TransferIssue("请先选择 CSV 或 SQL 文件。") }
        var batches = [TableBatch]()
        for url in urls {
            do {
                try Task.checkCancellation()
                guard url.isFileURL else { throw TransferIssue("请选择本机文件。") }
                guard ["csv", "sql"].contains(url.pathExtension.lowercased()) else {
                    throw TransferIssue("只支持 .csv 和 .sql 文件。")
                }
                let info = try url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
                guard info.isRegularFile == true, info.isSymbolicLink != true else {
                    throw TransferIssue("请直接选择原始 CSV 或 SQL 文件。")
                }
                let data = try Data(contentsOf: url, options: .mappedIfSafe)
                guard !data.contains(0), var source = String(data: data, encoding: .utf8) else {
                    throw TransferIssue("需要 UTF-8 纯文本。压缩文件或二进制备份请先转换为 CSV 或 SQL。")
                }
                if source.hasPrefix("\u{FEFF}") { source.removeFirst() }
                switch url.pathExtension.lowercased() {
                case "csv":
                    let name = url.deletingPathExtension().lastPathComponent.lowercased()
                    batches.append(try parseCSV(source, filename: name))
                case "sql":
                    var reader = DumpReader(source)
                    batches += try reader.read()
                default:
                    throw TransferIssue("只支持 .csv 和 .sql 文件。")
                }
            } catch let issue as TransferIssue {
                throw TransferIssue("\(url.lastPathComponent) · \(issue.localizedDescription)")
            }
        }
        return batches
    }

    static func csv(_ batch: TableBatch) throws -> Data {
        try batch.validate()
        // Quote *every* non-null field. In particular, "" differs from an
        // unquoted empty field. Double quotes are escaped using RFC 4180.
        func field(_ value: String?) -> String {
            guard let value else { return "" }
            return "\"" + value.replacingOccurrences(of: "\"", with: "\"\"") + "\""
        }
        var output = batch.columns.joined(separator: ",") + "\r\n"
        for row in batch.rows {
            output += row.map(field).joined(separator: ",") + "\r\n"
        }
        return Data(output.utf8)
    }

    static func sql(_ batches: [TableBatch]) throws -> Data {
        guard !batches.isEmpty else { throw TransferIssue("请选择要导出的表。") }
        var output = "-- Finance Board · UTF-8\nBEGIN;\n"
        for batch in batches {
            try batch.validate()
            let fields = batch.columns.map { "\"\($0)\"" }.joined(separator: ", ")
            let insert = "INSERT INTO \"\(batch.table)\" (\(fields)) "
            if batch.rows.isEmpty {
                // A valid, side-effect-free zero-row insert preserves the
                // presence and column order of an empty table on round trips.
                output += insert + "SELECT \(fields) FROM \"\(batch.table)\" WHERE 1=0;\n"
            }
            for row in batch.rows {
                let values = row.map { value in
                    value.map { "'" + $0.replacingOccurrences(of: "'", with: "''") + "'" } ?? "NULL"
                }
                output += insert + "VALUES (" + values.joined(separator: ", ") + ");\n"
            }
        }
        return Data((output + "COMMIT;\n").utf8)
    }

    private static func parseCSV(_ text: String, filename: String) throws -> TableBatch {
        let bytes = Array(text.utf8)
        var i = 0, records = [[String?]]()
        while i < bytes.count {
            if bytes[i] == 10 || bytes[i] == 13 { i += 1; continue }
            var row = [String?]()
            while true {
                if i < bytes.count, bytes[i] == 34 {
                    i += 1
                    var field = [UInt8]()
                    while true {
                        guard i < bytes.count else { throw TransferIssue("第 \(records.count + 1) 条记录的引号未闭合。") }
                        let byte = bytes[i]
                        i += 1
                        if byte == 34 {
                            guard i < bytes.count, bytes[i] == 34 else { break }
                            i += 1
                        }
                        field.append(byte)
                    }
                    row.append(String(decoding: field, as: UTF8.self))
                } else {
                    let start = i
                    while i < bytes.count, ![10, 13, 44].contains(bytes[i]) {
                        guard bytes[i] != 34 else { throw TransferIssue("第 \(records.count + 1) 条记录的引号位置无效。") }
                        i += 1
                    }
                    row.append(i == start ? nil : String(decoding: bytes[start..<i], as: UTF8.self))
                }
                if i == bytes.count || bytes[i] == 10 || bytes[i] == 13 { break }
                guard bytes[i] == 44 else { throw TransferIssue("第 \(records.count + 1) 条记录缺少逗号。") }
                i += 1
            }
            if let first = records.first, first.count != row.count {
                throw TransferIssue("第 \(records.count + 1) 条记录有 \(row.count) 列，表头有 \(first.count) 列。")
            }
            records.append(row)
        }
        guard let first = records.first else { throw TransferIssue("CSV 缺少表头。") }
        let columns = first.map { ($0 ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
        let header = Set(columns)
        let candidates = LocalTable.all.filter { header.isSubset(of: $0.columns) }
        let named = LocalTable.all.first {
            filename == $0.name || filename == $0.name + "_rows" || filename.hasPrefix($0.name + "_rows (")
        }
        let exact = candidates.filter { $0.columns.count == columns.count }
        let matches = exact.isEmpty ? candidates : exact
        guard let table = named ?? (matches.count == 1 ? matches.first : nil) else {
            throw TransferIssue("无法根据表头识别账本表。请保留原始列名，并使用如 accounts_rows.csv 的文件名。")
        }
        records.removeFirst()
        let result = TableBatch(table: table.name, columns: columns, rows: records)
        try result.validate()
        return result
    }
}

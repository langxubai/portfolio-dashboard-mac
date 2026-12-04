import Foundation

/// A deliberately small data grammar, never a SQL execution interface.
/// Skip metadata as complete statements, including comments, string literals
/// and dollar-quoted function bodies that might contain SQL-looking text.
struct DumpReader {
    private let bytes: [UInt8]
    private var i = 0
    private var end: Bool { i == bytes.count }
    private var current: UInt8? { end ? nil : bytes[i] }
    private var error: TransferIssue {
        let line = bytes[..<i].reduce(1) { $0 + ($1 == 10 ? 1 : 0) }
        return TransferIssue("第 \(line) 行附近存在不完整或不支持的 SQL。请导出带列名的 INSERT VALUES 或 COPY FROM stdin 文本。")
    }

    init(_ source: String) { bytes = Array(source.utf8) }

    mutating func read() throws -> [TableBatch] {
        var order = [[String]]()
        var groups = [[String]: [[String?]]]()
        var inTransaction = false
        while true {
            try trivia()
            if end { break }
            if consume(59) { continue }
            if consume(92) { // pg_dump versions using psql restriction guards.
                guard ["restrict", "unrestrict"].contains(try identifier()) else { throw error }
                while !end, current != 10 { i += 1 }
                continue
            }
            let command = try identifier()
            if command == "begin" { inTransaction = true }
            if command == "commit" || command == "end" { inTransaction = false }
            guard command == "insert" || command == "copy" else {
                guard ["begin", "commit", "end", "set", "reset", "select", "create", "alter", "drop",
                       "grant", "revoke", "comment", "security", "do", "analyze", "vacuum", "lock"].contains(command)
                else { throw error }
                try skipStatement()
                continue
            }
            if command == "insert" { try expect("into") }
            let relation = try tableName()
            guard let table = LocalTable.all.first(where: { relation == $0.name }) else {
                // Non-ledger COPY bodies are text, not SQL, even when they
                // happen to contain INSERT statements as field data.
                try skipStatement()
                if command == "copy" { _ = try copyRows(count: nil) }
                continue
            }
            let columns = try columnList()
            try TableBatch(table: table.name, columns: columns, rows: []).validate()
            let key = [table.name] + columns
            if groups[key] == nil { order.append(key); groups[key] = [] }
            if command == "copy" {
                try expect("from")
                try expect("stdin")
                try require(59)
                groups[key, default: []] += try copyRows(count: columns.count)
                continue
            }
            let operation = try identifier()
            if operation == "select" {
                // Only our own zero-row placeholder. No arbitrary SELECTs.
                for (offset, name) in columns.enumerated() {
                    if offset > 0 { try require(44) }
                    try expect(name)
                }
                try expect("from")
                guard try tableName() == relation else { throw error }
                try expect("where")
                try require(49); try require(61); try require(48); try require(59)
                continue
            }
            guard operation == "values" else { throw error }
            repeat {
                try require(40)
                var row = [String?]()
                repeat { row.append(try literal()) } while try match(44)
                guard row.count == columns.count else { throw error }
                try require(41)
                groups[key, default: []].append(row)
            } while try match(44)
            try require(59)
        }
        guard !inTransaction else { throw error }
        guard !order.isEmpty else { throw TransferIssue("未找到支持的账本数据，请检查是否仅导出了表结构。") }
        return order.map { TableBatch(table: $0[0], columns: Array($0.dropFirst()), rows: groups[$0] ?? []) }
    }

    private mutating func tableName() throws -> String? {
        let first = try identifier()
        if try match(46) {
            let name = try identifier()
            return first == "public" ? name : nil
        }
        return first
    }

    private mutating func columnList() throws -> [String] {
        try require(40)
        var columns = [String]()
        repeat { columns.append(try identifier()) } while try match(44)
        try require(41)
        return columns
    }

    private mutating func literal() throws -> String? {
        try trivia()
        let value: String?
        if current == 39 {
            value = try quoted(39)
        } else if (current == 101 || current == 69) && i + 1 < bytes.count && bytes[i+1] == 39 {
            i += 1
            value = try quoted(39, escaped: true)
        } else {
            let start = i
            while let c = current, ![9, 10, 13, 32, 44, 41, 58].contains(c) { i += 1 }
            let raw = String(decoding: bytes[start..<i], as: UTF8.self)
            switch raw.lowercased() {
            case "null": value = nil
            case "true", "false": value = raw.lowercased()
            default:
                guard raw.range(of: #"^[+-]?(?:[0-9]+(?:\.[0-9]*)?|\.[0-9]+)(?:[eE][+-]?[0-9]+)?$"#,
                                options: .regularExpression) != nil else { throw error }
                value = raw
            }
        }
        if try match(58) { // PostgreSQL literal type annotations.
            try require(58)
            var type = try identifier()
            if type == "pg_catalog" { try require(46); type = try identifier() }
            guard ["uuid", "text", "varchar", "json", "jsonb", "date", "timestamp", "timestamptz",
                   "numeric", "decimal", "bool", "boolean", "integer", "bigint", "int4", "int8"].contains(type)
            else { throw error }
            if type == "timestamp" {
                try trivia()
                if let byte = current, byte == 119 || byte == 87 {
                    guard ["with", "without"].contains(try identifier()) else { throw error }
                    try expect("time"); try expect("zone")
                }
            }
        }
        return value
    }

    private mutating func copyRows(count: Int?) throws -> [[String?]] {
        while current == 32 || current == 9 { i += 1 }
        _ = consume(13)
        guard consume(10) else { throw error }
        var rows = [[String?]]()
        while !end {
            let start = i
            while !end, current != 10 { i += 1 }
            let finish = i > start && bytes[i - 1] == 13 ? i - 1 : i
            let line = bytes[start..<finish]
            _ = consume(10)
            if line.elementsEqual([92, 46]) { return rows }
            guard let count else { continue }
            let fields = line.split(separator: 9, omittingEmptySubsequences: false)
            guard fields.count == count else { throw error }
            var row = [String?]()
            for field in fields {
                if field.elementsEqual([92, 78]) { row.append(nil); continue }
                var decoded = [UInt8]()
                var cursor = field.startIndex
                while cursor < field.endIndex {
                    let byte = bytes[cursor]
                    cursor += 1
                    if byte == 92 {
                        decoded.append(try unescape(&cursor, limit: field.endIndex))
                    } else { decoded.append(byte) }
                }
                row.append(try utf8(decoded))
            }
            rows.append(row)
        }
        throw error
    }

    private mutating func quoted(_ delimiter: UInt8, escaped: Bool = false) throws -> String {
        guard consume(delimiter) else { throw error }
        var result = [UInt8]()
        while !end {
            let c = bytes[i]
            i += 1
            if c == delimiter, !consume(delimiter) { return try utf8(result) }
            if escaped && c == 92 {
                var cursor = i
                result.append(try unescape(&cursor, limit: bytes.count))
                i = cursor
            } else { result.append(c) }
        }
        throw error
    }

    private func utf8(_ value: [UInt8]) throws -> String {
        guard !value.contains(0), let string = String(bytes: value, encoding: .utf8) else { throw error }
        return string
    }

    private func unescape(_ cursor: inout Int, limit: Int) throws -> UInt8 {
        guard cursor < limit else { throw error }
        let c = bytes[cursor]
        cursor += 1
        switch c {
        case 98: return 8
        case 102: return 12
        case 110: return 10
        case 114: return 13
        case 116: return 9
        case 118: return 11
        case 48...55, 120:
            let hex = c == 120
            if !hex { cursor -= 1 }
            let start = cursor
            while cursor < limit, cursor - start < (hex ? 2 : 3) {
                let d = bytes[cursor]
                guard hex ? ((48...57).contains(d) || (65...70).contains(d) || (97...102).contains(d))
                          : (48...55).contains(d) else { break }
                cursor += 1
            }
            guard let value = UInt8(String(decoding: bytes[start..<cursor], as: UTF8.self), radix: hex ? 16 : 8)
            else { throw error }
            return value
        case 117, 85: throw error // Do not silently corrupt unsupported E'\u…' escapes.
        default: return c
        }
    }

    private mutating func identifier() throws -> String {
        try trivia()
        if current == 34 { return try quoted(34) }
        let start = i
        while let c = current, isWord(c) { i += 1 }
        guard i > start else { throw error }
        return String(decoding: bytes[start..<i], as: UTF8.self).lowercased()
    }

    private func isWord(_ c: UInt8) -> Bool {
        (65...90).contains(c) || (97...122).contains(c) || (48...57).contains(c) || c == 95 || c >= 128
    }

    private mutating func expect(_ name: String) throws {
        guard try identifier() == name else { throw error }
    }

    private mutating func consume(_ c: UInt8) -> Bool {
        guard current == c else { return false }
        i += 1
        return true
    }

    private mutating func match(_ c: UInt8) throws -> Bool {
        try trivia()
        return consume(c)
    }

    private mutating func require(_ c: UInt8) throws {
        guard try match(c) else { throw error }
    }

    private mutating func trivia() throws {
        while let c = current {
            if c == 32 || (9...13).contains(c) { i += 1; continue }
            guard i + 1 < bytes.count else { break }
            if c == 45 && bytes[i + 1] == 45 {
                while !end, current != 10 { i += 1 }
            } else if c == 47 && bytes[i + 1] == 42 {
                i += 2
                var depth = 1
                while depth > 0 {
                    guard i + 1 < bytes.count else { throw error }
                    if bytes[i] == 47 && bytes[i+1] == 42 { depth += 1; i += 2 }
                    else if bytes[i] == 42 && bytes[i+1] == 47 { depth -= 1; i += 2 }
                    else { i += 1 }
                }
            } else { break }
        }
    }

    private mutating func skipStatement() throws {
        while true {
            try trivia()
            guard let c = current else { throw error }
            if consume(59) { return }
            if c == 39 || c == 34 {
                _ = try quoted(c)
            } else if (c == 101 || c == 69) && i + 1 < bytes.count && bytes[i + 1] == 39 {
                i += 1
                _ = try quoted(39, escaped: true)
            } else if consume(36) {
                let start = i - 1
                while let c = current, isWord(c) { i += 1 }
                guard consume(36) else { continue }
                let tag = bytes[start..<i]
                while !end, !bytes[i...].starts(with: tag) { i += 1 }
                guard !end else { throw error }
                i += tag.count
            } else { i += 1 }
        }
    }
}

import Foundation
import SQLite3
import XCTest
@testable import FinanceCore

final class TransferTests: XCTestCase {
    private func parse(_ text: String, named name: String = "data.sql") throws -> [TableBatch] {
        try parse(Data(text.utf8), named: name)
    }

    private func parse(_ data: Data, named name: String) throws -> [TableBatch] {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent(name)
        try data.write(to: file)
        return try LedgerTransfer.parse([file])
    }

    func testCSVRecognizesSupabaseAndPreservesEmptyFields() throws {
        let csv = "\u{FEFF}id,name,currency,created_at\r\n1,\"中,文 \"\"A\"\"\r\n行\",USD,\r\n2,\"\",EUR,\"\""
        let batch = try XCTUnwrap(parse(csv, named: "accounts_rows.csv").first)
        XCTAssertEqual(batch.table, "accounts")
        XCTAssertEqual(batch.rows, [["1", "中,文 \"A\"\r\n行", "USD", nil], ["2", "", "EUR", ""]])
        XCTAssertEqual(try parse(LedgerTransfer.csv(batch), named: "renamed.csv"), [batch])
    }

    func testRoundTripAllTablesAndEmptyTables() throws {
        let batches = LocalTable.all.enumerated().map { index, table in
            let values: [String?] = ["O'Brien", nil, "", "中文", "𝘈", "$$", "123456789012.34567890", #"\N"#,
                                     "{ \"k\": \"x,y\" }", "a' ; INSERT INTO x VALUES(42);--", "x\r\ny"]
            let row = table.columns.indices.map { values[$0 % values.count] }
            return TableBatch(table: table.name, columns: table.columns, rows: index == 0 ? [] : [row, row])
        }
        XCTAssertEqual(try parse(LedgerTransfer.sql(batches), named: "backup.sql"), batches)
        for batch in batches {
            XCTAssertEqual(try parse(LedgerTransfer.csv(batch), named: "mydata.csv"), [batch])
        }
        let empty = batches.map { TableBatch(table: $0.table, columns: $0.columns, rows: []) }
        XCTAssertEqual(try parse(LedgerTransfer.sql(empty), named: "empty.sql"), empty)
    }

    func testGeneratedSQLWorksAgainstTheActualSQLiteSchema() throws {
        // Only the output generated from this fixed fixture goes to SQLite.
        // The import path never sends file contents to sqlite3_exec.
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open(":memory:", &db), SQLITE_OK)
        defer { sqlite3_close(db) }
        for table in LocalTable.all {
            XCTAssertEqual(sqlite3_exec(db, table.createSQL, nil, nil, nil), SQLITE_OK)
        }
        let name = "账户 ' ); DELETE FROM accounts; -- \\\n💳"
        let batches = LocalTable.all.map { table in
            TableBatch(table: table.name, columns: table.columns, rows: table.name == "accounts"
                ? [["id", name, "USD", "2026-12-04T00:00:00Z"]] : [])
        }
        let sql = String(decoding: try LedgerTransfer.sql(batches), as: UTF8.self)
        XCTAssertEqual(sqlite3_exec(db, sql, nil, nil, nil), SQLITE_OK)
        var statement: OpaquePointer?
        XCTAssertEqual(sqlite3_prepare_v2(db, "SELECT name FROM accounts", -1, &statement, nil), SQLITE_OK)
        defer { sqlite3_finalize(statement) }
        XCTAssertEqual(sqlite3_step(statement), SQLITE_ROW)
        let bytes = try XCTUnwrap(sqlite3_column_text(statement, 0))
        XCTAssertEqual(String(cString: bytes), name)
        XCTAssertEqual(sqlite3_step(statement), SQLITE_DONE)
    }

    func testInsertCastsDecimalsAndSkippedStatements() throws {
        let sql = #"""
        -- A common pg_dump preamble
        \restrict local
        SET statement_timeout = 0;
        SELECT pg_catalog.set_config('search_path', '', false);
        CREATE FUNCTION public.example() RETURNS void AS $f$
          BEGIN INSERT INTO accounts(id) VALUES ('not data'); END;
        $f$ LANGUAGE plpgsql;
        /* nesting /* INSERT INTO accounts(id) VALUES ('ignored') */ */
        INSERT INTO "auth"."accounts" ("id") VALUES ('other');
        INSERT INTO "public"."accounts" ("name","id") VALUES
           ('An''s; -- ++', 'abc'::uuid), (E'x\n\\y', 'def');
        insert into accounts (name, id) values ('再来一行', 'ghi');
        INSERT INTO public.market_asset_snapshots (asset_id,current_price,history,quote_as_of)
        VALUES ('abc', 0001.2345678901234500, '{"2025-01-01": 3.2}'::jsonb, '2025-01-01 00:00:00+00'::timestamp with time zone);
        INSERT INTO public.alert_rules (id,is_active,target_value,time_window_minutes)
        VALUES ('a', true, 3.50e-1, NULL), ('b',false,-0.0123,60);
        \unrestrict local
        """#
        let batches = try parse(sql)
        XCTAssertEqual(batches.map(\.table), ["accounts", "market_asset_snapshots", "alert_rules"])
        XCTAssertEqual(batches.first?.rows, [["An's; -- ++", "abc"], ["x\n\\y", "def"], ["再来一行", "ghi"]])
        XCTAssertEqual(batches.dropFirst().first?.rows.first, ["abc", "0001.2345678901234500",
                                                              #"{"2025-01-01": 3.2}"#, "2025-01-01 00:00:00+00"])
        XCTAssertEqual(batches.last?.rows, [["a", "true", "3.50e-1", nil], ["b", "false", "-0.0123", "60"]])
    }

    func testPgDumpCopyReadsTextAndSkipsOtherSchemas() throws {
        let text = """
        COPY auth.accounts (field) FROM stdin;
        INSERT INTO accounts (id) VALUES ('ignored');
        \\.
        COPY "public"."accounts" (id,name,currency) FROM stdin;
        aa\t中\\t文\\n\\134\\x41\tUSD
        ab\t\\\\N\t\\N
        \\.
        COPY public.assets (id,symbol) FROM stdin;
        \\.
        """
        let batches = try parse(text.replacingOccurrences(of: "\n", with: "\r\n"))
        XCTAssertEqual(batches.map(\.table), ["accounts", "assets"])
        XCTAssertEqual(batches.first?.rows, [["aa", "中\t文\n\\A", "USD"], ["ab", "\\N", nil]])
        XCTAssertEqual(batches.last?.rows, [])
    }

    func testRejectsTruncatedOrUnsafeStatementsEvenAfterValidRows() throws {
        let good = "INSERT INTO accounts (id) VALUES ('0001');\n"
        let bad = [
            "COPY accounts (id) FROM stdin;\na\n",
            "COPY accounts (id) FROM '/a/file';",
            "INSERT INTO accounts (id) VALUES ('a'",
            "INSERT INTO accounts (id) VALUES ('a','b');",
            "INSERT INTO accounts (id) VALUES (gen_random_uuid());",
            "INSERT INTO accounts (id) VALUES ('a') ON CONFLICT DO NOTHING;",
            "INSERT INTO accounts (id) SELECT id FROM accounts;",
            "INSERT INTO accounts (id,id) VALUES ('a','b');",
            "INSERT INTO accounts (unknown) VALUES ('a');",
            "UPDATE accounts SET name = 'X';",
            "DELETE FROM accounts;",
            "BEGIN;\n" + good,
            "\\i file.sql",
            "/* missing terminator"
        ]
        for statement in bad {
            XCTAssertThrowsError(try parse(good + statement), statement)
        }
        XCTAssertThrowsError(try parse("CREATE TABLE accounts (id text);"))
        XCTAssertThrowsError(try LedgerTransfer.sql([.init(table: "accounts; DROP TABLE assets", columns: ["id"], rows: [])]))
    }

    func testRejectsWrongOrBrokenCSVAndBinaryData() throws {
        for invalid in ["", "id,name,currency\n1,2\n", "id,id\n1,2", "id,unknown\n1,x",
                        "id,name,currency\n1,\"abc\"xyz,USD", "id,name\n1,\"bad", "id,name\n1,a\"b",
                        "id,name\n1,\u{0}"] {
            XCTAssertThrowsError(try parse(invalid, named: "accounts.csv"), invalid)
        }
        XCTAssertThrowsError(try parse(Data([255, 255]), named: "data.sql"))
        XCTAssertThrowsError(try parse("id,name,currency\n1,x,USD", named: "readme.txt"))
    }
}

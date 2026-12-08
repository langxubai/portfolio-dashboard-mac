import Foundation
import XCTest
@testable import FinanceCore

final class LocalExchangeTests: XCTestCase {
    private let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    private let account = "a0000000-0000-4000-8000-000000000001"
    private let asset = "b0000000-0000-4000-8000-000000000002"
    private let stamp = "2026-01-02 12:34:56.123456+00"
    private var all: Set<String> { Set(LocalTable.all.map(\.name)) }

    override func setUpWithError() throws {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }
    override func tearDownWithError() throws { try FileManager.default.removeItem(at: root) }
    private func open(_ name: String = "source") throws -> LocalDatabase {
        try LocalDatabase(url: root.appendingPathComponent(name + ".sqlite3"))
    }

    private func fixture() throws -> [TableBatch] {
        let sql = """
        SET client_encoding = 'UTF8';
        COPY public.transactions (id, account_id, asset_id, trade_type, price, quantity, trade_time, created_at) FROM stdin;
        \(UUID().uuidString)\t\(account)\t\(asset)\tBUY\t10.1234\t5.00010009\t\(stamp)\t\(stamp)
        \\.
        INSERT INTO "public"."assets" ("id", "symbol", "name", "asset_type", "created_at", "currency")
        VALUES ('\(asset)', 'ETF', '指数', 'ETF', '\(stamp)', 'USD');
        INSERT INTO public.accounts (id,name,currency,created_at)
        VALUES ('\(account)', '储蓄, O''Brien
        "A"', 'USD','\(stamp)');
        INSERT INTO public.alert_rules (id,asset_id,rule_type,direction,target_value,is_active,created_at)
        VALUES ('\(UUID().uuidString)','\(asset)','TARGET_PRICE','UP',100,'t','\(stamp)');
        INSERT INTO public.custom_asset_prices (id,asset_id,price,recorded_at)
        VALUES ('\(UUID().uuidString)','\(asset)',8.1234,'\(stamp)');
        INSERT INTO public.market_asset_snapshots (asset_id,symbol,source,current_price,quote_as_of,history,quote_error,updated_at)
        VALUES ('\(asset)','ETF','sample',11.01234567,'2026-01-02','{"2026-01-01":10.01111111}'::jsonb,'','\(stamp)');
        INSERT INTO public.market_fx_snapshots (pair,target_currency,base_currency,rate,status,as_of,updated_at)
        VALUES ('USD/CNY','USD','CNY',7.0000000001,'ok','2026-01-02','\(stamp)');
        """
        let file = root.appendingPathComponent("supabase.sql")
        try Data(sql.utf8).write(to: file)
        return try LedgerTransfer.parse([file])
    }

    func testBackfillPersistsAndResolvesImportedSaleOnlyAfterEnoughUnitsArrive() throws {
        let db = try open()
        let saleID = UUID().uuidString.lowercased()
        let sale = "2026-01-05 12:00:00+00"
        let sold = TableBatch(table: "transactions",
                              columns: ["id","account_id","asset_id","trade_type","price","quantity","trade_time","created_at"],
                              rows: [[saleID, account, asset, "SELL", "12", "7.00010009", sale, sale]])
        try db.commit(db.preview(fixture() + [sold]))
        func snapshot() throws -> PortfolioSnapshot { try open().ledger().snapshot(at: .now) }
        func credit(_ type: String, _ day: String, _ price: Decimal) throws {
            try db.save(.record(.init(id: UUID().uuidString.lowercased(), accountID: account, assetID: asset,
                                      tradeType: type, tradeTime: try XCTUnwrap(LedgerDates.parse(day)),
                                      quantity: 1, price: price)))
        }
        let issue = try XCTUnwrap(snapshot().warningDetails?.first { $0.kind == .oversold })
        XCTAssertEqual(issue.accountID, account)
        XCTAssertEqual(issue.assetID, asset)
        try credit("SHARE_DIVIDEND", "2026-01-03T12:00:00Z", 0)
        XCTAssertTrue(try snapshot().warningDetails?.contains { $0.kind == .oversold } == true)
        try credit("REINVEST", "2026-01-04T12:00:00Z", 10)
        let fixed = try snapshot()
        XCTAssertFalse(fixed.warningDetails?.contains { $0.kind == .oversold } == true)
        XCTAssertTrue(fixed.holdings.isEmpty)
        XCTAssertEqual(fixed.records.first { $0.id == saleID }?.quantity, Decimal(string: "7.00010009"))
        XCTAssertEqual(try fixed.deletion(accountID: account).records.count, 4)
    }

    func testDistributionAndGiftImportValidationAndBackupRoundTrip() throws {
        let source = try open()
        let base = try fixture()
        func batch(_ type: String, _ price: String, _ quantity: String) -> TableBatch {
            TableBatch(table: "transactions",
                       columns: ["id","account_id","asset_id","quantity","trade_type","price","trade_time","created_at"],
                       rows: [[UUID().uuidString, account, asset, quantity, type, price, stamp, stamp]])
        }
        for bad in [batch("SHARE_DIVIDEND", "1", "1"), batch("SHARE_DIVIDEND", "0", "0"),
                    batch("GIFT", "1", "1"), batch("GIFT", "-1", "1"), batch("GIFT", "0", "0"),
                    batch("GIFT", "0", "-1"), batch("GIFT", "0", "0.123456789"),
                    batch("REINVEST", "0", "1"), batch("REINVEST", "2", "-1")] {
            XCTAssertThrowsError(try source.preview(base + [bad]))
        }
        try source.commit(source.preview(base + [batch("SHARE_DIVIDEND", "0", "0.12345678"),
                                                 batch("GIFT", "0", "0.00000001"),
                                                 batch("BUY", "0", "1"),
                                                 batch("REINVEST", "5.1111", "0.1")]))
        let records = try source.export(all)
        for sql in [true, false] {
            let url = root.appendingPathComponent(sql ? "saved.sql" : "csv")
            try LocalExport.write(records, sql: sql, to: url)
            let files = try sql ? [url] : FileManager.default.contentsOfDirectory(at: url, includingPropertiesForKeys: nil)
            let restored = try open(sql ? "sql-backup" : "csv-backup")
            try restored.commit(restored.preview(LedgerTransfer.parse(files)))
            XCTAssertEqual(try restored.export(all), records)
            let state = try restored.ledger().snapshot(at: .now)
            XCTAssertEqual(state.holdings.first?.quantity, Decimal(string: "6.22355688"))
            XCTAssertEqual(state.records.filter { $0.tradeType == "GIFT" }.count, 1)
            XCTAssertEqual(state.records.first { $0.tradeType == "GIFT" }?.quantity, Decimal(string: "0.00000001"))
            XCTAssertEqual(state.records.first { $0.tradeType == "BUY" && $0.price == 0 }?.quantity, 1)
        }
    }

    func testEntireLedgerRestoresFromEitherFormatWithNoLoss() throws {
        let source = try open()
        let plan = try source.preview(fixture())
        XCTAssertEqual(plan.summary.count, 7)
        XCTAssertEqual(try open().counts().values.reduce(0, +), 0)
        try source.commit(plan)
        let records = try open().export(all)
        XCTAssertEqual(records.count, 7)
        XCTAssertTrue(records.allSatisfy { $0.rows.count == 1 })
        XCTAssertEqual(try source.rows("transactions").first?["trade_time"], "2026-01-02T12:34:56.123456+00:00")
        XCTAssertEqual(try source.alertRules().first?.project, "local")
        XCTAssertEqual(try source.ledger().trades.first?.quantity, Decimal(string: "5.00010009"))
        XCTAssertEqual(try source.ledger().snapshot(at: .now).holdings.first?.fxToCNY, Decimal(string: "7.0000000001"))
        for sql in [true, false] {
            let url = root.appendingPathComponent(sql ? "saved.sql" : "csv")
            try LocalExport.write(records, sql: sql, to: url)
            XCTAssertThrowsError(try LocalExport.write(records, sql: sql, to: url))
            let files = try sql ? [url] : FileManager.default.contentsOfDirectory(at: url, includingPropertiesForKeys: nil)
            let restored = try open(sql ? "sql-backup" : "csv-backup")
            let batches = try LedgerTransfer.parse(files.reversed())
            try restored.commit(restored.preview(batches))
            XCTAssertEqual(try restored.export(all), records)
            let again = try restored.preview(batches)
            XCTAssertEqual(again.summary.count, 0)
            XCTAssertEqual(again.summary.skipped.values.reduce(0,+), 7)
            for file in files {
                let mode = try FileManager.default.attributesOfItem(atPath: file.path)[.posixPermissions] as? NSNumber
                XCTAssertEqual(mode?.intValue, 0o600)
            }
        }
    }

    func testOrphanMalformedAndConflictingRowsCannotPartiallyImport() throws {
        let database = try open()
        let batches = try fixture()
        let orphan = batches.filter { $0.table != "assets" }
        let tooPrecise = TableBatch(table: "transactions",
                                    columns: ["id", "account_id", "asset_id", "trade_type", "price", "quantity", "trade_time", "created_at"],
                                    rows: [[UUID().uuidString, account, asset, "BUY", "1", "0.999999999", stamp, stamp]])
        XCTAssertThrowsError(try database.preview(batches + [tooPrecise]))
        XCTAssertThrowsError(try database.preview(orphan))
        XCTAssertEqual(try database.rows("accounts").count, 0)
        for value in ["NaN", "5 dollars", "0.00001", "1e999", "2'"] {
            let bad = TableBatch(table: "custom_asset_prices", columns: ["id", "asset_id", "price"],
                                 rows: [[UUID().uuidString, asset, value]])
            XCTAssertThrowsError(try database.preview(batches + [bad]))
            XCTAssertEqual(try database.rows("assets").count, 0)
        }
        let plan = try database.preview(batches)
        try open().save(.createAccount(.init(id: account, name: "另一账户", currency: "USD")))
        XCTAssertThrowsError(try database.commit(plan))
        XCTAssertEqual(try database.rows("accounts").first?["name"], "另一账户")
        XCTAssertEqual(try database.rows("assets").count, 0)
    }

    func testUnrelatedExtensionRejectedBeforeOpening() throws {
        let other = root.appendingPathComponent("never-created.ics")
        XCTAssertThrowsError(try LedgerTransfer.parse([other])) {
            XCTAssertTrue($0.localizedDescription.contains("只支持 .csv 和 .sql"))
        }
    }

    func testProjectionSelectionAndUnsafeIdentifiers() throws {
        let database = try open()
        try database.commit(database.preview(fixture()))
        XCTAssertEqual(try database.export(["transactions","assets"]).map(\.table), ["assets","transactions"])
        XCTAssertThrowsError(try database.export([]))
        XCTAssertThrowsError(try database.export(["sqlite_master"]))
        XCTAssertThrowsError(try database.preview([.init(table: "accounts", columns: ["id", "name)", "currency"], rows: [])]))
        let url = root.appendingPathComponent("source.sqlite3")
        let mode = try FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? NSNumber
        XCTAssertEqual(mode?.intValue, 0o600)
        let alias = root.appendingPathComponent("alias.sqlite3")
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: url)
        XCTAssertThrowsError(try LocalDatabase(url: alias))
    }
}

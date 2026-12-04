import Foundation
import XCTest
@testable import FinanceCore

final class ManualPriceTests: XCTestCase {
    private let asset = LedgerAsset(id: UUID().uuidString.lowercased(), symbol: "MANUAL", name: "手工净值",
                                    assetType: "Custom", currency: "CNY")
    private let now = LedgerDates.parse("2026-12-04T00:30:00+08:00")!
    private let yesterday = LedgerDates.parse("2026-12-03T23:59:59+08:00")!

    private func fixture() throws -> (LocalDatabase, URL) {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        addTeardownBlock { try FileManager.default.removeItem(at: folder) }
        let url = folder.appendingPathComponent("local.sqlite3")
        let db = try LocalDatabase(url: url)
        try db.save(.createAsset(asset))
        return (db, url)
    }

    func testShanghaiCalendarAndBackfillDoNotReplaceTheLatestPrice() throws {
        let (db, url) = try fixture()
        XCTAssertEqual(ManualPriceDay.key(now), "2026-12-04")
        XCTAssertEqual(ManualPriceDay.key(yesterday), "2026-12-03")
        let account = LedgerAccount(id: UUID().uuidString.lowercased(), name: "示例", currency: "CNY")
        try db.save(.createAccount(account))
        try db.save(.record(.init(id: UUID().uuidString.lowercased(), accountID: account.id, assetID: asset.id,
                                  tradeType: "BUY", tradeTime: now.addingTimeInterval(-10 * 86_400),
                                  quantity: 5, price: 7)))
        XCTAssertNil(try db.ledger().snapshot(at: now).holdings.first?.price)
        try db.applyManualPrice(.init(asset: asset, action: .add(day: now, price: "12.1234")), now: now)
        try db.applyManualPrice(.init(asset: asset, action: .add(day: yesterday, price: "9.9")), now: now)
        let reopened = try LocalDatabase(url: url)
        let rows = try reopened.manualPrices(for: asset)
        XCTAssertEqual(rows.map(\.day), ["2026-12-04", "2026-12-03"])
        XCTAssertEqual(rows.first?.recordedAt, now)
        let updated = try reopened.ledger().snapshot(at: now)
        XCTAssertEqual(updated.holdings.first?.valueCNY, Decimal(string: "60.617"))
        XCTAssertEqual(updated.performance.map { $0.date.formatted(LedgerDates.day) }, ["2026-12-03", "2026-12-04"])
        XCTAssertEqual(updated.performance.map(\.valueCNY), [Decimal(string: "49.5")!, Decimal(string: "60.617")!])
        XCTAssertEqual(try reopened.ledger().snapshot(at: yesterday).holdings.first?.price, Decimal(string: "9.9"))
        XCTAssertTrue(try db.rows("market_asset_snapshots").isEmpty)
        XCTAssertFalse(MarketQuotes.supports(.init(id: asset.id, symbol: "AAPL", assetType: "Custom", currency: "USD")))
    }

    func testDuplicateGuardAndCorrectionKeepImportedTimestampAndSiblings() throws {
        let (db, url) = try fixture()
        let raw = "2026-12-03T16:09:00.123456+00:00"
        for timestamp in [raw, "2026-12-04T00:01:00+08:00"] {
            try db.execute("INSERT INTO custom_asset_prices (id,asset_id,price,recorded_at) VALUES (?,?,?,?)",
                           [UUID().uuidString.lowercased(), asset.id, "3.5", timestamp])
        }
        let second = try LocalDatabase(url: url)
        let original = try XCTUnwrap(db.manualPrices(for: asset).first)
        XCTAssertEqual(original.day, "2026-12-04")
        XCTAssertThrowsError(try second.applyManualPrice(.init(asset: asset, action: .add(day: now, price: "5")), now: now))
        try second.applyManualPrice(.init(asset: asset, action: .correct(original, price: "0")), now: now)
        let entries = try db.manualPrices(for: asset)
        XCTAssertEqual(entries.count, 2)
        XCTAssertEqual(entries[0].rawTimestamp, raw)
        XCTAssertEqual(entries[0].price, 0)
        XCTAssertEqual(entries[1].price, Decimal(string: "3.5"))
        XCTAssertThrowsError(try db.applyManualPrice(.init(asset: asset, action: .correct(original, price: "8")), now: now))
        XCTAssertThrowsError(try db.applyManualPrice(.init(asset: asset, action: .remove(original)), now: now))
        try db.applyManualPrice(.init(asset: asset, action: .remove(entries[0])), now: now)
        XCTAssertEqual(try second.manualPrices(for: asset), [entries[1]])
    }

    func testPrecisionAndFutureDates() throws {
        let (db, _) = try fixture()
        for value in ["-1", "1e3", "+1", ".001", "44.", "1.00001", "12.12 CNY", "100000000000000", "NaN", ""] {
            XCTAssertThrowsError(try db.applyManualPrice(.init(asset: asset, action: .add(day: now, price: value)), now: now))
        }
        XCTAssertThrowsError(try db.applyManualPrice(.init(asset: asset,
                                                          action: .add(day: now.addingTimeInterval(5), price: "1")), now: now))
        XCTAssertTrue(try db.manualPrices(for: asset).isEmpty)
        let maximum = "99999999999999.9999"
        try db.applyManualPrice(.init(asset: asset, action: .add(day: now, price: maximum)), now: now)
        XCTAssertEqual(try db.manualPrices(for: asset).first?.rawPrice, maximum)
    }

    func testCannotPriceListedOrStaleAssetAndCannotDeleteAnotherAssetsRecord() throws {
        let (db, _) = try fixture()
        let stock = LedgerAsset(id: UUID().uuidString.lowercased(), symbol: "AAPL", name: "Apple", assetType: "Stock", currency: "USD")
        let other = LedgerAsset(id: UUID().uuidString.lowercased(), symbol: "M2", name: "第二项", assetType: "Custom", currency: "USD")
        try db.save(.createAsset(stock))
        try db.save(.createAsset(other))
        let action = ManualPriceChange.Action.add(day: now, price: "2")
        XCTAssertThrowsError(try db.applyManualPrice(.init(asset: stock, action: action), now: now))
        let forged = LedgerAsset(id: stock.id, symbol: stock.symbol, name: stock.name, assetType: "Custom", currency: stock.currency)
        XCTAssertThrowsError(try db.applyManualPrice(.init(asset: forged, action: action), now: now))
        try db.applyManualPrice(.init(asset: asset, action: action), now: now)
        let entry = try XCTUnwrap(db.manualPrices(for: asset).first)
        XCTAssertThrowsError(try db.applyManualPrice(.init(asset: other, action: .remove(entry)), now: now))
        try db.execute("UPDATE assets SET currency='EUR' WHERE id=?", [asset.id])
        XCTAssertThrowsError(try db.applyManualPrice(.init(asset: asset, action: .remove(entry)), now: now))
        XCTAssertEqual(try db.rows("custom_asset_prices").count, 1)
    }
}

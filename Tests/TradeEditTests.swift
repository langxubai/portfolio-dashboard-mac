import Foundation
import XCTest
@testable import FinanceCore

final class TradeEditTests: XCTestCase {
    private let account = LedgerAccount(id: UUID().uuidString.lowercased(), name: "甲", currency: "CNY")
    private let asset = LedgerAsset(id: UUID().uuidString.lowercased(), symbol: "ONE", name: "一",
                                    assetType: "ETF", currency: "CNY")
    private let start = Date(timeIntervalSince1970: 1_735_776_000)

    private func database() throws -> (URL, LocalDatabase) {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let url = folder.appendingPathComponent("edit.sqlite3")
        let db = try LocalDatabase(url: url)
        addTeardownBlock { try FileManager.default.removeItem(at: folder) }
        try db.save(.createAccount(account))
        try db.save(.createAsset(asset))
        return (url, db)
    }

    @discardableResult
    private func add(_ db: LocalDatabase, _ kind: String, _ quantity: Decimal, at offset: TimeInterval) throws -> String {
        let id = UUID().uuidString.lowercased()
        try db.save(.record(.init(id: id, accountID: account.id, assetID: asset.id, tradeType: kind,
                                  tradeTime: start.addingTimeInterval(offset), quantity: quantity, price: 10)))
        return id
    }

    private func row(_ db: LocalDatabase, _ id: String) throws -> LedgerEntry {
        try XCTUnwrap(db.ledger().snapshot(at: .now).records.first { $0.id == id })
    }

    private func edit(_ old: LedgerEntry, kind: String? = nil, quantity: Decimal? = nil, price: Decimal? = nil,
                      at date: Date? = nil, accountID: String? = nil, assetID: String? = nil,
                      id: String? = nil) -> LedgerChange {
        .updateTrade(before: old, after: .init(id: id ?? old.id, accountID: accountID ?? old.accountID,
                                              assetID: assetID ?? old.assetID, tradeType: kind ?? old.tradeType,
                                              tradeTime: date ?? old.date, quantity: quantity ?? old.quantity,
                                              price: price ?? old.price))
    }

    func testEightDigitEditKeepsOriginalIdentityTimestampsAndTieOrderAfterReopen() throws {
        let (url, db) = try database()
        let buy = try add(db, "BUY", 2, at: 0)
        let sale = try add(db, "SELL", 1, at: 1)
        let timestamp = "2025-01-02T08:00:00.123456+08:00"
        for (id, created) in [(buy, "2025-01-03T00:00:00Z"), (sale, "2025-01-04T00:00:00Z")] {
            try db.execute("UPDATE transactions SET trade_time=?, created_at=? WHERE id=?", [timestamp, created, id])
        }
        let original = try row(db, buy)
        let unaffected = try row(db, sale)
        let quantity = Decimal(string: "3.12345678")!
        let price = Decimal(string: "5.4321")!
        try db.save(edit(original, kind: "REINVEST", quantity: quantity, price: price))
        let reopened = try LocalDatabase(url: url)
        let raw = try XCTUnwrap(reopened.query("SELECT * FROM transactions WHERE id=?", [buy]).first)
        XCTAssertEqual(raw["created_at"], "2025-01-03T00:00:00Z")
        XCTAssertEqual(raw["trade_time"], timestamp)
        XCTAssertEqual(raw["quantity"], "3.12345678")
        XCTAssertEqual(raw["price"], "5.4321")
        let result = try reopened.ledger().snapshot(at: .now)
        XCTAssertEqual(result.records.map(\.id), [sale, buy])
        XCTAssertEqual(result.records.first, unaffected)
        XCTAssertEqual(result.records.last?.tradeType, "REINVEST")
        XCTAssertEqual(result.holdings.first?.quantity, quantity - 1)
        XCTAssertEqual(result.holdings.first?.averageCost, price)
        XCTAssertFalse(result.warnings.contains(LedgerWarning.Kind.oversold.title))
    }

    func testSwitchingBetweenCashAndShareDividendRecomputesOversellWithoutChangingSale() throws {
        let (_, db) = try database()
        try add(db, "BUY", 1, at: 0)
        let units = Decimal(string: "0.00012345")!
        let extra = try add(db, "BUY", units, at: 1)
        let sale = try add(db, "SELL", 1 + units, at: 2)
        let originalSale = try row(db, sale)
        try db.save(edit(row(db, extra), kind: "DIVIDEND", price: 1))
        XCTAssertTrue(try db.ledger().snapshot(at: .now).warnings.contains(LedgerWarning.Kind.oversold.title))
        try db.save(edit(row(db, extra), kind: "SHARE_DIVIDEND", price: 0))
        let result = try db.ledger().snapshot(at: .now)
        XCTAssertFalse(result.warnings.contains(LedgerWarning.Kind.oversold.title))
        XCTAssertTrue(result.holdings.isEmpty)
        XCTAssertEqual(result.records.count, 3)
        XCTAssertEqual(try row(db, sale), originalSale)
        XCTAssertEqual(try row(db, extra).quantity, units)
        XCTAssertNoThrow(try result.deletion(accountID: account.id))
    }

    func testShareDividendCanBeEditedBackToZeroPriceBuyOrExplicitGift() throws {
        let (url, db) = try database()
        let units = try XCTUnwrap(Decimal(string: "0.12345678"))
        let id = UUID().uuidString.lowercased()
        try db.save(.record(.init(id: id, accountID: account.id, assetID: asset.id,
                                  tradeType: "SHARE_DIVIDEND", tradeTime: start, quantity: units, price: 0)))
        let original = try row(db, id)
        try db.save(edit(original, kind: "BUY", price: 0))
        let reopened = try LocalDatabase(url: url)
        let zeroBuy = try row(reopened, id)
        XCTAssertEqual(zeroBuy.tradeType, "BUY")
        XCTAssertEqual(zeroBuy.quantity, units)
        XCTAssertEqual(zeroBuy.price, 0)
        XCTAssertEqual(zeroBuy.date, original.date)
        try reopened.save(edit(zeroBuy, kind: "SHARE_DIVIDEND"))
        try reopened.save(edit(row(reopened, id), kind: "GIFT"))
        let gift = try row(db, id)
        XCTAssertEqual(gift.tradeType, TradeKind.gift.rawValue)
        XCTAssertEqual(gift.quantity, units)
        XCTAssertEqual(gift.price, 0)
        XCTAssertEqual(try db.rows("transactions").count, 1)
        try db.save(edit(gift, kind: "BUY", price: 11))
        XCTAssertEqual(try db.ledger().snapshot(at: .now).holdings.first?.averageCost, 11)
    }

    func testGiftPersistsAsSalableSharesAndSupportsClosedCycleSelection() throws {
        let (url, db) = try database()
        let giftID = UUID().uuidString.lowercased()
        let units = try XCTUnwrap(Decimal(string: "1.12345678"))
        try db.save(.record(.init(id: giftID, accountID: account.id, assetID: asset.id, tradeType: "GIFT",
                                  tradeTime: start, quantity: units, price: 0)))
        let reopened = try LocalDatabase(url: url)
        let open = try reopened.ledger().snapshot(at: .now)
        XCTAssertEqual(open.holdings.first?.quantity, units)
        XCTAssertEqual(open.holdings.first?.averageCost, 0)
        XCTAssertEqual(open.availableToSell(accountID: account.id, assetID: asset.id, at: .now), units)
        XCTAssertThrowsError(try open.deletion(accountID: account.id))
        XCTAssertThrowsError(try add(reopened, "SELL", 2, at: 1))
        let saleID = try add(reopened, "SELL", units, at: 1)
        let closed = try db.ledger().snapshot(at: .now)
        XCTAssertTrue(closed.holdings.isEmpty)
        XCTAssertFalse(closed.warnings.contains(LedgerWarning.Kind.oversold.title))
        let cycle = try XCTUnwrap(closed.closedTrades(containing: try row(db, giftID)))
        XCTAssertEqual(Set(cycle.records.map(\.id)), [giftID, saleID])
        XCTAssertNoThrow(try closed.deletion(accountID: account.id))
    }

    func testEditWrongSideThenEnterCorrectTradeWithNewSaleLimit() throws {
        let (_, db) = try database()
        let first = try add(db, "BUY", 5, at: 0)
        try add(db, "SELL", 3, at: 1)
        try db.save(edit(row(db, first), kind: "SELL"))
        let incorrect = try db.ledger().snapshot(at: .now)
        XCTAssertTrue(incorrect.warnings.contains(LedgerWarning.Kind.oversold.title))
        XCTAssertThrowsError(try incorrect.deletion(accountID: account.id))
        try db.save(edit(row(db, first), kind: "BUY"))
        let corrected = try db.ledger().snapshot(at: .now)
        XCTAssertFalse(corrected.warnings.contains(LedgerWarning.Kind.oversold.title))
        XCTAssertEqual(corrected.holdings.first?.quantity, 2)
        XCTAssertThrowsError(try add(db, "SELL", 3, at: 2))
        try add(db, "SELL", 2, at: 2)
        XCTAssertTrue(try db.ledger().snapshot(at: .now).holdings.isEmpty)
    }

    func testMoveTradeAcrossAccountsAssetsAndDates() throws {
        let (_, db) = try database()
        let other = LedgerAccount(id: UUID().uuidString.lowercased(), name: "乙", currency: "CNY")
        let destination = LedgerAsset(id: UUID().uuidString.lowercased(), symbol: "TWO", name: "二",
                                      assetType: "Stock", currency: "CNY")
        try db.save(.createAccount(other))
        try db.save(.createAsset(destination))
        let first = try add(db, "BUY", 5, at: 0)
        let second = try add(db, "BUY", 1, at: 1)
        let newDate = start.addingTimeInterval(2)
        try db.save(edit(row(db, first), at: newDate, accountID: other.id, assetID: destination.id))
        let state = try db.ledger().snapshot(at: .now)
        XCTAssertEqual(state.records.map(\.id), [first, second])
        XCTAssertEqual(state.records.first?.date, newDate)
        XCTAssertEqual(state.accounts.map(\.transactionCount), [1, 1])
        XCTAssertEqual(state.holdings.first { $0.accountID == other.id && $0.assetID == destination.id }?.quantity, 5)
        XCTAssertEqual(state.holdings.first { $0.accountID == account.id && $0.assetID == asset.id }?.quantity, 1)
    }

    func testStaleEditCannotOverwriteAnotherChangeOrRecreateDeletedRow() throws {
        let (url, db) = try database()
        let id = try add(db, "BUY", 4, at: 0)
        let old = try row(db, id)
        let writer = try LocalDatabase(url: url)
        try writer.save(edit(old, quantity: 8))
        XCTAssertThrowsError(try db.save(edit(old, price: 12)))
        let actual = try row(db, id)
        XCTAssertEqual(actual.quantity, 8)
        XCTAssertEqual(actual.price, old.price)
        try writer.delete(writer.ledger().snapshot(at: .now).deletion(recordIDs: [id]))
        XCTAssertThrowsError(try db.save(edit(actual, price: 12)))
        XCTAssertTrue(try db.rows("transactions").isEmpty)
    }

    func testRejectsInvalidFieldsNoOpChangedIDAndSharedEdit() throws {
        let (_, db) = try database()
        let id = try add(db, "BUY", 1, at: 0)
        let old = try row(db, id)
        let other = UUID().uuidString.lowercased()
        let state = try db.ledger().snapshot(at: .now)
        XCTAssertThrowsError(try edit(old, price: 2).validate(in: state, precision: .shared))
        for invalid in [edit(old), edit(old, quantity: 2, id: other), edit(old, kind: "UNKNOWN"),
                        edit(old, price: -1), edit(old, quantity: 0), edit(old, quantity: -1),
                        edit(old, kind: "SELL", price: 0), edit(old, kind: "DIVIDEND", price: 0),
                        edit(old, kind: "GIFT", price: 1), edit(old, kind: "GIFT", price: -1),
                        edit(old, price: Decimal(string: "1.00001")!),
                        edit(old, quantity: Decimal(string: "1.000000001")!),
                        edit(old, kind: "SHARE_DIVIDEND", price: 1), edit(old, kind: "REINVEST", price: 0),
                        edit(old, accountID: other), edit(old, assetID: other),
                        edit(old, at: Date().addingTimeInterval(3600))] {
            XCTAssertThrowsError(try db.save(invalid))
        }
        XCTAssertEqual(try row(db, id), old)
        XCTAssertEqual(try db.rows("transactions").count, 1)
    }

    func testPreviewUsesCreationOrderAtNewTimeAndDoesNotWrite() throws {
        let (_, db) = try database()
        let buy = try add(db, "BUY", 5, at: 0)
        let sell = try add(db, "SELL", 3, at: 1)
        try db.execute("UPDATE transactions SET created_at='2025-01-04T00:00:00Z' WHERE id=?", [buy])
        try db.execute("UPDATE transactions SET created_at='2025-01-03T00:00:00Z' WHERE id=?", [sell])
        let old = try row(db, buy)
        let change = edit(old, at: try row(db, sell).date)
        guard case .updateTrade(_, let next) = change else { return XCTFail() }
        let preview = try db.previewTradeEdit(before: old, after: next)
        XCTAssertEqual(preview.map(\.kind), [.oversold])
        XCTAssertEqual(try row(db, buy), old)
        XCTAssertFalse(try db.ledger().snapshot(at: .now).warnings.contains(LedgerWarning.Kind.oversold.title))
        try db.save(change)
        let saved = try db.ledger().snapshot(at: .now)
        XCTAssertEqual(saved.warningDetails?.filter { $0.kind == .oversold }, preview)
    }

    func testPreviewIncludesOldPositionWhenMovingABuyAndOmitsUnrelatedWarnings() throws {
        let (_, db) = try database()
        let other = LedgerAccount(id: UUID().uuidString.lowercased(), name: "乙", currency: "CNY")
        try db.save(.createAccount(other))
        let buy = try add(db, "BUY", 2, at: 0)
        try add(db, "SELL", 1, at: 1)
        let old = try row(db, buy)
        let move = edit(old, accountID: other.id)
        guard case .updateTrade(_, let next) = move else { return XCTFail() }
        let preview = try db.previewTradeEdit(before: old, after: next)
        XCTAssertEqual(preview.map(\.accountID), [account.id])
        try db.save(move)
        let new = try row(db, buy)
        guard case .updateTrade(_, let repriced) = edit(new, price: 13) else { return XCTFail() }
        XCTAssertTrue(try db.previewTradeEdit(before: new, after: repriced).isEmpty)
    }

    func testDemoReplaysInOrderAndLeavesPersistedLedgerUntouched() throws {
        let (_, db) = try database()
        let buy = try add(db, "BUY", 3, at: 0)
        let sale = try add(db, "SELL", 2, at: 1)
        var demo = try db.ledger()
        let old = try row(db, buy)
        let now = Date()
        try demo.apply(edit(old, price: 15), at: now)
        XCTAssertThrowsError(try demo.apply(edit(old, quantity: 7), at: now))
        let revised = demo.snapshot(at: now)
        XCTAssertEqual(revised.holdings.first?.averageCost, 15)
        let updated = try XCTUnwrap(revised.records.first { $0.id == buy })
        try demo.apply(edit(updated, at: start.addingTimeInterval(2)), at: now)
        let moved = demo.snapshot(at: now)
        XCTAssertEqual(moved.records.map(\.id), [buy, sale])
        XCTAssertTrue(moved.warnings.contains(LedgerWarning.Kind.oversold.title))
        XCTAssertEqual(moved.holdings.first?.quantity, 3)
        XCTAssertEqual(try row(db, buy), old)
    }
}

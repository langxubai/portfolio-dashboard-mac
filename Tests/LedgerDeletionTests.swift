import Foundation
import XCTest
@testable import FinanceCore

final class LedgerDeletionTests: XCTestCase {
    private let primary = LedgerAccount(id: UUID().uuidString.lowercased(), name: "测试账户", currency: "CNY")
    private let other = LedgerAccount(id: UUID().uuidString.lowercased(), name: "测试账户", currency: "HKD")
    private let fund = LedgerAsset(id: UUID().uuidString.lowercased(), symbol: "510300.SS", name: "测试指数",
                                   assetType: "ETF", currency: "CNY")
    private let custom = LedgerAsset(id: UUID().uuidString.lowercased(), symbol: "PRIVATE", name: "手工测试",
                                     assetType: "Custom", currency: "CNY")
    private let start = Date(timeIntervalSince1970: 1_735_776_000)

    private func database() throws -> (URL, LocalDatabase) {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let url = folder.appendingPathComponent("deletion.sqlite3")
        let db = try LocalDatabase(url: url)
        addTeardownBlock { try FileManager.default.removeItem(at: folder) }
        try db.save(.createAccount(primary))
        try db.save(.createAccount(other))
        try db.save(.createAsset(fund))
        try db.save(.createAsset(custom))
        return (url, db)
    }

    @discardableResult
    private func add(_ db: LocalDatabase, _ kind: String, _ seconds: TimeInterval,
                     quantity: Decimal = 1, account: LedgerAccount? = nil, asset: LedgerAsset? = nil) throws -> String {
        let id = UUID().uuidString.lowercased()
        try db.save(.record(.init(id: id, accountID: (account ?? primary).id, assetID: (asset ?? fund).id,
                                  tradeType: kind, tradeTime: start.addingTimeInterval(seconds), quantity: quantity, price: 10)))
        return id
    }

    private func snapshot(_ db: LocalDatabase) throws -> PortfolioSnapshot {
        try db.ledger().snapshot(at: .now)
    }

    func testSuggestedRoundTripStaysInOneAccountAndDoesNotPickDividendsOrOtherCycles() throws {
        let (_, db) = try database()
        let old = try add(db, "BUY", 0)
        try add(db, "SELL", 1)
        let first = try add(db, "BUY", 2, quantity: 3)
        let partial = try add(db, "SELL", 3, quantity: 1)
        let dividend = try add(db, "DIVIDEND", 4)
        try add(db, "BUY", 5, account: other)
        let last = try add(db, "SELL", 6, quantity: 2)
        let snapshot = try snapshot(db)
        let row = try XCTUnwrap(snapshot.records.first { $0.id == partial })
        let group = try XCTUnwrap(snapshot.closedTrades(containing: row))
        XCTAssertEqual(group.records.map(\.id), [last, partial, first])
        XCTAssertNil(snapshot.closedTrades(containing: try XCTUnwrap(snapshot.records.first { $0.id == dividend })))
        try db.delete(group)
        let remaining = try db.ledger().snapshot(at: .now)
        XCTAssertEqual(remaining.records.count, 4)
        XCTAssertTrue(remaining.records.contains { $0.id == old })
        XCTAssertTrue(remaining.records.contains { $0.id == dividend })
        XCTAssertEqual(remaining.holdings.map(\.accountID), [other.id])
    }

    func testLaterRepurchaseIsNotIncludedWhenChoosingEarlierClosedRoundTrip() throws {
        let (_, db) = try database()
        let buy = try add(db, "BUY", 0)
        let sale = try add(db, "SELL", 1)
        let later = try add(db, "BUY", 2)
        let current = try snapshot(db)
        let row = try XCTUnwrap(current.records.first { $0.id == buy })
        let group = try XCTUnwrap(current.closedTrades(containing: row))
        XCTAssertEqual(group.records.map(\.id), [sale, buy])
        try db.delete(group)
        XCTAssertEqual(try snapshot(db).records.map(\.id), [later])
    }

    func testUnpricedFractionalHoldingBlocksOnlyAccountRemoval() throws {
        let (_, db) = try database()
        let buy = try add(db, "BUY", 0, quantity: Decimal(string: "1.0001")!)
        let sell = try add(db, "SELL", 1)
        let dividend = try add(db, "DIVIDEND", 2)
        let current = try snapshot(db)
        let holding = try XCTUnwrap(current.holdings.first)
        XCTAssertNil(holding.price)
        XCTAssertEqual(holding.quantity, Decimal(string: "0.0001")!)
        XCTAssertNoThrow(try current.deletion(recordIDs: [buy, sell]))
        XCTAssertNoThrow(try current.deletion(recordIDs: [dividend]))
        XCTAssertThrowsError(try current.deletion(accountID: primary.id))
        XCTAssertEqual(try db.rows("transactions").count, 3)
    }

    func testOneSidedDeletionCanReopenPositionButIncompleteSelectionsAreRejected() throws {
        let (_, db) = try database()
        let buy = try add(db, "BUY", 0)
        let sell = try add(db, "SELL", 1)
        let current = try snapshot(db)
        XCTAssertTrue(current.holdings.isEmpty)
        XCTAssertNoThrow(try current.deletion(recordIDs: [buy]))
        let plan = try current.deletion(recordIDs: [sell])
        XCTAssertThrowsError(try current.deletion(recordIDs: []))
        XCTAssertThrowsError(try current.deletion(recordIDs: [buy, sell, "missing"]))
        XCTAssertThrowsError(try current.deletion(accountID: "missing"))
        XCTAssertEqual(try db.rows("transactions").count, 2)
        try db.delete(plan)
        let after = try snapshot(db)
        XCTAssertEqual(after.records.map(\.id), [buy])
        XCTAssertEqual(after.holdings.first?.quantity, 1)
        XCTAssertThrowsError(try after.deletion(accountID: primary.id))
    }

    func testDeletionCanLeaveIntermediateOversellWithWarningAndNewSalesRemainChecked() throws {
        let (_, db) = try database()
        let firstBuy = try add(db, "BUY", 0)
        let firstSale = try add(db, "SELL", 1)
        let laterBuy = try add(db, "BUY", 2)
        let lastSale = try add(db, "SELL", 3)
        // The remaining sale would precede the remaining purchase.
        try db.delete(snapshot(db).deletion(recordIDs: [firstBuy, lastSale]))
        let after = try snapshot(db)
        XCTAssertEqual(after.records.map(\.id), [laterBuy, firstSale])
        let warning = try XCTUnwrap(after.warningDetails?.first { $0.kind == .oversold })
        XCTAssertEqual(warning.accountID, primary.id)
        XCTAssertEqual(warning.assetID, fund.id)
        XCTAssertTrue(after.warnings.contains(LedgerWarning.Kind.oversold.title))
        XCTAssertThrowsError(try after.deletion(accountID: primary.id))
        XCTAssertThrowsError(try add(db, "SELL", 3, quantity: 2))
        XCTAssertEqual(try db.rows("transactions").count, 2)
        try add(db, "BUY", 0)
        let restored = try snapshot(db)
        XCTAssertFalse(restored.warningDetails?.contains { $0.kind == .oversold } == true)
        XCTAssertEqual(restored.holdings.first?.quantity, 1)
    }

    func testWrongSideSaleCanBeRemovedAndReenteredAsPurchaseAfterReopen() throws {
        let (url, db) = try database()
        let wrong = try add(db, "BUY", 0, quantity: 5)
        let sale = try add(db, "SELL", 1, quantity: 3)
        // A legacy import can contain a wrong direction that new entry would reject.
        try db.execute("UPDATE transactions SET trade_type='SELL' WHERE id=?", [wrong])
        let before = try snapshot(db)
        XCTAssertEqual(before.warningDetails?.filter { $0.kind == .oversold }.count, 2)
        XCTAssertThrowsError(try before.deletion(accountID: primary.id))
        let plan = try before.deletion(recordIDs: [wrong])
        XCTAssertNil(plan.account)
        XCTAssertEqual(plan.records.map(\.id), [wrong])
        try db.delete(plan)
        let reopened = try LocalDatabase(url: url)
        let partial = try snapshot(reopened)
        XCTAssertEqual(partial.records.map(\.id), [sale])
        XCTAssertEqual(partial.warningDetails?.filter { $0.kind == .oversold }.count, 1)
        XCTAssertThrowsError(try add(reopened, "SELL", 0, quantity: 5))
        let corrected = try add(reopened, "BUY", 0, quantity: 5)
        let after = try snapshot(db)
        XCTAssertEqual(after.records.map(\.id), [sale, corrected])
        XCTAssertFalse(after.warningDetails?.contains { $0.kind == .oversold } == true)
        XCTAssertEqual(after.holdings.first?.quantity, 2)
        XCTAssertThrowsError(try add(db, "SELL", 2, quantity: 3))
        try add(db, "SELL", 2, quantity: 2)
        XCTAssertTrue(try snapshot(db).holdings.isEmpty)
    }

    func testSelectedRoundTripAndDividendDeleteIndependently() throws {
        let (url, db) = try database()
        let buy = try add(db, "BUY", 0, quantity: 3)
        let dividend = try add(db, "DIVIDEND", 1)
        let firstSale = try add(db, "SELL", 2, quantity: 2)
        let lastSale = try add(db, "SELL", 3)
        let plan = try snapshot(db).deletion(recordIDs: [buy, firstSale, lastSale])
        XCTAssertNil(plan.account)
        XCTAssertEqual(Set(plan.records.map(\.id)), [buy, firstSale, lastSale])
        try db.delete(plan)
        let reopened = try LocalDatabase(url: url)
        let current = try snapshot(reopened)
        XCTAssertEqual(current.records.map(\.id), [dividend])
        XCTAssertEqual(current.accounts.first { $0.id == primary.id }?.transactionCount, 1)
        try reopened.delete(current.deletion(recordIDs: [dividend]))
        XCTAssertTrue(try snapshot(db).records.isEmpty)
        XCTAssertEqual(try db.rows("accounts").count, 2)
        XCTAssertThrowsError(try db.delete(plan))
    }

    func testAnotherHoldingInSameAccountPreventsOnlyAccountRemoval() throws {
        let (_, db) = try database()
        let buy = try add(db, "BUY", 0)
        let sale = try add(db, "SELL", 1)
        let held = try add(db, "BUY", 2, asset: custom)
        let current = try snapshot(db)
        XCTAssertThrowsError(try current.deletion(accountID: primary.id))
        XCTAssertNoThrow(try current.deletion(recordIDs: [buy, sale, held]))
        try db.delete(current.deletion(recordIDs: [buy, sale]))
        let after = try snapshot(db)
        XCTAssertEqual(after.records.map(\.id), [held])
        XCTAssertEqual(after.holdings.first?.assetID, custom.id)
    }

    func testClosedAccountRemovalKeepsOtherAccountAndAssetDataAfterReopen() throws {
        let (url, db) = try database()
        let buy = try add(db, "BUY", 0)
        let sell = try add(db, "SELL", 1)
        let dividend = try add(db, "DIVIDEND", 2, asset: custom)
        let held = try add(db, "BUY", 3, account: other)
        try db.applyManualPrice(.init(asset: custom, action: .add(day: start, price: "1.5")))
        try db.cache(quotes: [fund.id: .init(price: 11, date: start, source: "test")],
                     rates: ["HKD": 1], at: start.addingTimeInterval(60), rateAsOf: "2025-01-02")
        let rule = MonitorRule(asset: fund.historyInstrument, kind: .priceAbove, threshold: 20, project: "local")
        try db.applyAlert(.create(rule))
        let protected = ["assets", "custom_asset_prices", "alert_rules", "market_asset_snapshots", "market_fx_snapshots"]
        let before = try protected.map { try db.rows($0) }
        XCTAssertTrue(before.allSatisfy { !$0.isEmpty })
        let plan = try snapshot(db).deletion(accountID: primary.id)
        XCTAssertEqual(plan.account?.id, primary.id)
        XCTAssertEqual(Set(plan.records.map(\.id)), [buy, sell, dividend])
        try db.delete(plan)
        let reopened = try LocalDatabase(url: url)
        let after = try snapshot(reopened)
        XCTAssertEqual(after.accounts.map(\.id), [other.id])
        XCTAssertEqual(after.records.map(\.id), [held])
        XCTAssertEqual(after.holdings.first?.accountID, other.id)
        XCTAssertEqual(try protected.map { try reopened.rows($0) }, before)
        XCTAssertTrue(try reopened.query("PRAGMA foreign_key_check").isEmpty)
    }

    func testEmptyAccountRemovalAndStaleRename() throws {
        let (url, db) = try database()
        let empty = try snapshot(db).deletion(accountID: primary.id)
        XCTAssertTrue(empty.records.isEmpty)
        var renamed = primary
        renamed.name = "已改名"
        try LocalDatabase(url: url).save(.updateAccount(before: primary, after: renamed))
        XCTAssertThrowsError(try db.delete(empty))
        try db.delete(snapshot(db).deletion(accountID: primary.id))
        XCTAssertEqual(try snapshot(db).accounts.map(\.id), [other.id])
    }

    func testFutureTransactionOnlyBlocksAccountAndCannotBeSelectedFromVisibleRecords() throws {
        let (_, db) = try database()
        let buy = try add(db, "BUY", 0)
        let sale = try add(db, "SELL", 1)
        let future = try add(db, "BUY", 2)
        try db.execute("UPDATE transactions SET trade_time=? WHERE id=?",
                       [LocalDatabase.stamp(Date().addingTimeInterval(86_400)), future])
        let current = try snapshot(db)
        XCTAssertTrue(current.holdings.isEmpty)
        XCTAssertEqual(current.scheduledRecords.map(\.id), [future])
        XCTAssertThrowsError(try current.deletion(accountID: primary.id))
        XCTAssertThrowsError(try current.deletion(recordIDs: [future]))
        try db.delete(current.deletion(recordIDs: [buy, sale]))
        XCTAssertEqual(try snapshot(db).scheduledRecords.map(\.id), [future])
        XCTAssertTrue(try snapshot(db).records.isEmpty)
    }

    func testUnlinkedImportedTradePreventsAccountRemoval() throws {
        let (_, db) = try database()
        let id = try add(db, "BUY", 0)
        let visible = try add(db, "DIVIDEND", 1)
        try db.execute("UPDATE transactions SET asset_id=NULL WHERE id=?", [id])
        let current = try snapshot(db)
        XCTAssertEqual(current.records.map(\.id), [visible])
        XCTAssertTrue(current.holdings.isEmpty)
        XCTAssertThrowsError(try current.deletion(accountID: primary.id))
        try db.delete(current.deletion(recordIDs: [visible]))
        XCTAssertEqual(try db.rows("transactions").first?["id"], id)
        XCTAssertEqual(try db.rows("transactions").count, 1)
    }

    func testSelectedPriceChangeInvalidatesBothPlansButNewPositionOnlyInvalidatesAccountPlan() throws {
        let (url, db) = try database()
        let buy = try add(db, "BUY", 0)
        let sale = try add(db, "SELL", 1)
        let writer = try LocalDatabase(url: url)
        let current = try snapshot(db)
        let byRecords = try current.deletion(recordIDs: [buy, sale])
        let byAccount = try current.deletion(accountID: primary.id)
        try writer.execute("UPDATE transactions SET price='11' WHERE id=?", [buy])
        XCTAssertThrowsError(try db.delete(byRecords))
        XCTAssertThrowsError(try db.delete(byAccount))
        let refreshed = try snapshot(db)
        let trades = try refreshed.deletion(recordIDs: [buy, sale])
        let account = try refreshed.deletion(accountID: primary.id)
        let added = try add(writer, "BUY", 2)
        XCTAssertThrowsError(try db.delete(account))
        try db.delete(trades)
        XCTAssertEqual(try snapshot(db).records.map(\.id), [added])
    }

    func testUnselectedChangeSurvivesButMissingSelectedRowCancelsEntireBatch() throws {
        let (url, db) = try database()
        let first = try add(db, "BUY", 0)
        let second = try add(db, "BUY", 1)
        let third = try add(db, "BUY", 2)
        let writer = try LocalDatabase(url: url)
        let plan = try snapshot(db).deletion(recordIDs: [first, second])
        try writer.execute("UPDATE transactions SET quantity='8' WHERE id=?", [third])
        try db.delete(plan)
        let surviving = try snapshot(db)
        XCTAssertEqual(surviving.records.map(\.id), [third])
        XCTAssertEqual(surviving.holdings.first?.quantity, 8)
        let fourth = try add(db, "BUY", 3)
        let batch = try snapshot(db).deletion(recordIDs: [third, fourth])
        try writer.delete(snapshot(writer).deletion(recordIDs: [third]))
        XCTAssertThrowsError(try db.delete(batch))
        XCTAssertEqual(try snapshot(db).records.map(\.id), [fourth])
    }

    func testFailedAccountDeleteRollsBackTransactionDeletes() throws {
        let (_, db) = try database()
        try add(db, "BUY", 0)
        try add(db, "SELL", 1)
        let plan = try snapshot(db).deletion(accountID: primary.id)
        let before = try db.rows("transactions")
        try db.execute("""
            CREATE TEMP TRIGGER block_account BEFORE DELETE ON accounts
            BEGIN SELECT RAISE(ABORT, 'simulated failure'); END
            """)
        XCTAssertThrowsError(try db.delete(plan))
        XCTAssertEqual(try db.rows("transactions"), before)
        XCTAssertEqual(try db.rows("accounts").count, 2)
    }

    func testDemoRevalidatesAndRemainsIndependentOfLocalLedger() throws {
        let (_, db) = try database()
        let buy = try add(db, "BUY", 0)
        let sale = try add(db, "SELL", 1)
        var data = try db.ledger()
        let now = Date()
        let current = data.snapshot(at: now)
        let trades = try current.deletion(recordIDs: [buy, sale])
        let account = try current.deletion(accountID: primary.id)
        try data.delete(trades, at: now)
        XCTAssertTrue(data.trades.isEmpty)
        XCTAssertThrowsError(try data.delete(account, at: now))
        let empty = try data.snapshot(at: now).deletion(accountID: primary.id)
        try data.delete(empty, at: now)
        XCTAssertEqual(data.accounts.map(\.id), [other.id])
        XCTAssertEqual(try snapshot(db).records.count, 2)
    }
}

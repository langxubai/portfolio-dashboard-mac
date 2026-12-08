import Foundation
import XCTest
@testable import FinanceCore

final class LocalOperationsTests: XCTestCase {
    private let account = LedgerAccount(id: UUID().uuidString.lowercased(), name: "本地账户", currency: "CNY")
    private let asset = LedgerAsset(id: UUID().uuidString.lowercased(), symbol: "VOO", name: "指数",
                                    assetType: "ETF", currency: "USD")
    private let day = Date(timeIntervalSince1970: 1_735_776_000)

    private func database() throws -> (URL, LocalDatabase) {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        addTeardownBlock { try FileManager.default.removeItem(at: folder) }
        let url = folder.appendingPathComponent("ledger.sqlite")
        let db = try LocalDatabase(url: url)
        try db.save(.createAccount(account))
        try db.save(.createAsset(asset))
        return (url, db)
    }

    private func trade(_ type: String, _ units: Decimal, after: TimeInterval = 0, assetID: String? = nil) -> LedgerChange {
        .record(.init(id: UUID().uuidString.lowercased(), accountID: account.id, assetID: assetID ?? asset.id,
                      tradeType: type, tradeTime: day.addingTimeInterval(after), quantity: units, price: Decimal(string: "10.1256")!))
    }

    func testLedgerSurvivesReopenAndRevalidatesBackdatedSalesAndDeletes() throws {
        let (url, db) = try database()
        let second = try LocalDatabase(url: url)
        try db.save(trade("BUY", Decimal(string: "10.0001")!))
        try db.save(trade("SELL", 8, after: 300))
        XCTAssertThrowsError(try second.save(trade("SELL", Decimal(string: "2.0002")!, after: 60)))
        XCTAssertThrowsError(try second.save(.deleteAccount(account)))
        let reopened = try LocalDatabase(url: url).ledger().snapshot(at: day.addingTimeInterval(600))
        XCTAssertEqual(reopened.records.count, 2)
        XCTAssertEqual(reopened.accounts.first?.transactionCount, 2)
        XCTAssertEqual(reopened.holdings.first?.quantity, Decimal(string: "2.0001")!)
        XCTAssertEqual(reopened.holdings.first?.averageCost, Decimal(string: "10.1256")!)
        XCTAssertNil(reopened.holdings.first?.price)
    }

    func testRoundingAcrossInputModesSurvivesReopenAndDeletion() throws {
        let (url, db) = try database()
        let buy = try TradeInput(basis: .priceAmount, price: "3", quantity: "", amount: "1")
        for i in 0..<3 { try db.save(trade("BUY", buy.quantity, after: Double(i))) }
        let sale = try TradeInput(basis: .quantityAmount, price: "", quantity: "1", amount: "3")
        try db.save(trade("SELL", sale.quantity, after: 3))
        let reopened = try LocalDatabase(url: url)
        let state = try reopened.ledger().snapshot(at: .now)
        XCTAssertTrue(state.holdings.isEmpty)
        XCTAssertEqual(state.records.map(\.quantity), [1, buy.quantity, buy.quantity, buy.quantity])
        let plan = try state.deletion(accountID: account.id)
        XCTAssertTrue(plan.usedShareTolerance)
        try reopened.delete(plan)
        XCTAssertTrue(try db.rows("transactions").isEmpty)
        XCTAssertTrue(try db.rows("accounts").isEmpty)
    }

    func testAccountCorrectionsConflictAndEmptyAccountRemoval() throws {
        let (_, db) = try database()
        var corrected = account
        corrected.name = "个人账户 'A'，现金"
        corrected.currency = "USD"
        try db.save(.updateAccount(before: account, after: corrected))
        XCTAssertThrowsError(try db.save(.deleteAccount(account)))
        XCTAssertEqual(try db.ledger().accounts.first?.name, corrected.name)
        try db.save(.deleteAccount(corrected))
        XCTAssertTrue(try db.ledger().accounts.isEmpty)
        XCTAssertEqual(try db.ledger().assets.count, 1)
    }

    func testManualValuationUsesLatestApplicableRecord() throws {
        let (_, db) = try database()
        let custom = LedgerAsset(id: UUID().uuidString.lowercased(), symbol: "PRIVATE", name: "自定义",
                                 assetType: "Custom", currency: "CNY")
        try db.save(.createAsset(custom))
        try db.save(trade("BUY", 5, assetID: custom.id))
        for offset in [20, 0, 10] {
            try db.execute("INSERT INTO custom_asset_prices (id,asset_id,price,recorded_at) VALUES (?,?,?,?)",
                           [UUID().uuidString.lowercased(), custom.id, String(offset + 1),
                            LocalDatabase.stamp(day.addingTimeInterval(Double(offset)))])
        }
        let snapshot = try db.ledger().snapshot(at: day.addingTimeInterval(15))
        XCTAssertEqual(snapshot.holdings.first?.price, 11)
        XCTAssertEqual(snapshot.holdings.first?.valueCNY, 55)
        let displayed = HoldingQuoteTime(try XCTUnwrap(snapshot.holdings.first), timeZone: .gmt)
        XCTAssertEqual(displayed.detail, ManualPriceDay.key(day.addingTimeInterval(10)))
        XCTAssertNil(displayed.clock)
    }

    func testMarketAndRateCachePreservesImportedHistoryAndNewerObservations() throws {
        let (url, db) = try database()
        try db.save(trade("BUY", 2))
        let quote = MarketQuote(price: Decimal(string: "123.45678901")!, date: day, source: "腾讯行情")
        let fetched = day.addingTimeInterval(90)
        try db.cache(quotes: [asset.id: quote], rates: ["USD": Decimal(string: "7.1234567891")!], at: fetched, rateAsOf: "2025-01-02")
        try db.execute("UPDATE market_asset_snapshots SET history=?, history_status='ok',history_source='original'",
                       [#"{"2024-12-31":99.125}"#])
        let old = MarketQuote(price: 1, date: day.addingTimeInterval(-3600), source: "旧行情")
        try db.cache(quotes: [asset.id: old], rates: ["USD": 4], at: fetched, rateAsOf: "2024-12-31")
        let first = try db.ledger()
        XCTAssertEqual(first.rates.first?.rate, Decimal(string: "7.1234567891")!)
        XCTAssertEqual(first.rates.first?.pair, "USD/CNY")
        XCTAssertEqual(first.rates.first?.asOf, "2025-01-02")
        XCTAssertEqual(first.quotes.first?.currentPrice, Decimal(string: "123.45678901")!)
        XCTAssertEqual(first.quotes.first?.quoteFetchedAt, fetched)
        XCTAssertEqual(LedgerDates.parse(first.quotes.first?.quoteAsOf), day)
        let latest = MarketQuote(price: 127, date: day.addingTimeInterval(60), source: "腾讯行情")
        try db.cache(quotes: [asset.id: latest], rates: ["USD": Decimal(string: "7.2")!], at: fetched, rateAsOf: "2025-01-02")
        let reopened = try LocalDatabase(url: url).ledger()
        XCTAssertEqual(reopened.quotes.first?.history["2024-12-31"], 99.125)
        XCTAssertEqual(try db.rows("market_asset_snapshots").first?["history_source"], "original")
        XCTAssertEqual(reopened.snapshot(at: fetched).holdings.first?.valueCNY, Decimal(string: "1828.8")!)
    }

    func testAlertPausePreventsLateReceiptAndLocalOneShotCanBeRearmed() throws {
        let (url, db) = try database()
        let helper = try LocalDatabase(url: url)
        let market = MarketAsset(id: asset.id, symbol: asset.symbol, assetType: asset.assetType, currency: asset.currency)
        var rule = MonitorRule(asset: market, kind: .priceAbove, threshold: 100, project: "local")
        try db.applyAlert(.create(rule))
        let first = try XCTUnwrap(helper.alertRules().first)
        XCTAssertEqual(first.project, "local")
        try db.applyAlert(.setEnabled(first, false))
        XCTAssertThrowsError(try helper.applyAlert(.triggered(first, day)))
        let paused = try XCTUnwrap(helper.alertRules().first)
        XCTAssertNil(paused.remoteLastTriggered)
        try db.applyAlert(.setEnabled(paused, true))
        try helper.applyAlert(.triggered(try XCTUnwrap(helper.alertRules().first), day))
        let completed = try XCTUnwrap(db.alertRules().first)
        XCTAssertFalse(completed.enabled)
        XCTAssertEqual(completed.remoteLastTriggered, day)
        try db.applyAlert(.setEnabled(completed, true))
        let rearmed = try XCTUnwrap(helper.alertRules().first)
        XCTAssertNil(rearmed.remoteLastTriggered)
        XCTAssertTrue(rearmed.enabled)
        try db.applyAlert(.remove(rearmed))
        XCTAssertTrue(try helper.alertRules().isEmpty)
        rule.project = "other.supabase.co"
        XCTAssertThrowsError(try db.applyAlert(.create(rule)))
    }

    func testWindowAlertRetainsCooldownAndRemainsActiveAfterTrigger() throws {
        let (_, db) = try database()
        let market = MarketAsset(id: asset.id, symbol: asset.symbol, assetType: asset.assetType, currency: asset.currency)
        let rule = MonitorRule(asset: market, kind: .amountDown, threshold: Decimal(string: "2.3")!, windowMinutes: 30,
                               cooldownMinutes: 90, project: "local")
        try db.applyAlert(.create(rule))
        let before = try XCTUnwrap(db.alertRules().first)
        try db.applyAlert(.triggered(before, day))
        let after = try XCTUnwrap(db.alertRules().first)
        XCTAssertTrue(after.enabled)
        XCTAssertEqual(after.kind, .amountDown)
        XCTAssertEqual(after.windowMinutes, 30)
        XCTAssertEqual(after.cooldownMinutes, 90)
        XCTAssertEqual(after.remoteLastTriggered, day)
        XCTAssertThrowsError(try db.applyAlert(.remove(before)))
    }
}

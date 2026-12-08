import XCTest
@testable import FinanceCore

final class HistoryStoreTests: XCTestCase {
    private let fund = LedgerAsset(id: UUID().uuidString.lowercased(), symbol: "VOO", name: "ETF",
                                   assetType: "ETF", currency: "USD")
    private let account = LedgerAccount(id: UUID().uuidString.lowercased(), name: "投资", currency: "USD")
    private let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    private var url: URL { root.appendingPathComponent("local.sqlite3") }
    private var friday: Date { stamp("2025-01-10T23:00:00Z") }

    private func stamp(_ raw: String) -> Date { LedgerDates.parse(raw)! }

    private func setupDatabase() throws -> LocalDatabase {
        let db = try LocalDatabase(url: url)
        try db.save(.createAccount(account))
        try db.save(.createAsset(fund))
        return db
    }

    override func tearDownWithError() throws {
        if FileManager.default.fileExists(atPath: root.path) { try FileManager.default.removeItem(at: root) }
    }

    private func trade(_ db: LocalDatabase, on date: String, sell: Bool = false, item: LedgerAsset? = nil) throws {
        try db.save(.record(.init(id: UUID().uuidString.lowercased(), accountID: account.id,
                                  assetID: (item ?? fund).id, tradeType: sell ? "SELL" : "BUY",
                                  tradeTime: stamp(date), quantity: 1, price: 100)))
    }

    private func row(_ db: LocalDatabase, at date: Date? = nil, force: Bool = false) throws -> HistoryRow {
        try XCTUnwrap(db.historyRows(at: date ?? friday, force: force).first { $0.id == fund.id })
    }

    func testExtendedQuoteMovesValuationWithoutMakingOrReplacingADailyClose() throws {
        let db = try setupDatabase()
        try trade(db, on: "2025-01-10T16:00:00Z")
        let latest = stamp("2025-01-10T22:45:00Z")
        func cache(_ price: Decimal, _ date: Date, _ source: String) throws {
            try db.cache(quotes: [fund.id: .init(price: price, date: date, source: source)],
                         rates: ["USD": 7], at: friday)
        }
        try cache(115, latest, "Yahoo 盘后分钟")
        let pending = try db.ledger()
        XCTAssertTrue(try XCTUnwrap(pending.quotes.first).history.isEmpty)
        let current = pending.snapshot(at: friday)
        XCTAssertEqual(current.overview.valueCNY, 805)
        XCTAssertEqual(current.overview.unrealizedCNY, 105)
        XCTAssertEqual(try XCTUnwrap(current.overview.currentReturn), 0.15, accuracy: 1e-10)
        XCTAssertFalse(try XCTUnwrap(current.holdings.first).stale)
        try db.storeHistory(asset: fund, prices: ["2025-01-10": 107], source: "close", issue: nil, at: friday)
        try cache(116, latest, "Yahoo 盘后分钟")
        try cache(107, stamp("2025-01-10T21:00:00Z"), "腾讯行情")
        try cache(999, friday.addingTimeInterval(60), "腾讯行情")
        let reopened = try LocalDatabase(url: url).ledger()
        XCTAssertEqual(reopened.quotes.first?.history, ["2025-01-10": 107])
        let holding = try XCTUnwrap(reopened.snapshot(at: friday.addingTimeInterval(601)).holdings.first)
        XCTAssertEqual(holding.price, 116)
        XCTAssertEqual(holding.quoteDate, latest)
        XCTAssertTrue(holding.stale)
    }

    func testListedFundKeepsMinutePrecisionAndIndependentNAVHistory() throws {
        let db = try setupDatabase()
        let etf = LedgerAsset(id: UUID().uuidString.lowercased(), symbol: "510300", name: "沪深 ETF",
                              assetType: "FundCN", currency: "CNY")
        try db.save(.createAsset(etf))
        try trade(db, on: "2025-01-09T03:00:00Z", item: etf)
        let at = stamp("2025-01-10T06:41:00Z")
        try db.cache(quotes: [etf.id: .init(price: 4, date: at, source: "腾讯行情")], rates: [:], at: at)
        let ledger = try db.ledger()
        XCTAssertTrue(try XCTUnwrap(ledger.quotes.first).history.isEmpty)
        XCTAssertEqual(try db.rows("market_asset_snapshots").first?["quote_kind"], "market")
        let holding = try XCTUnwrap(ledger.snapshot(at: at).holdings.first)
        XCTAssertEqual(HoldingQuoteTime(holding, timeZone: try XCTUnwrap(TimeZone(identifier: "Asia/Shanghai"))).clock, "14:41")
    }

    func testFirstGiftOrDistributionStartsHistoryEvenWithoutAPurchase() throws {
        let db = try setupDatabase()
        for (kind, date, price) in [("REINVEST", "2025-01-08", 10), ("SHARE_DIVIDEND", "2025-01-07", 0),
                                    ("GIFT", "2025-01-06", 0)] {
            try db.save(.record(.init(id: UUID().uuidString.lowercased(), accountID: account.id,
                                      assetID: fund.id, tradeType: kind, tradeTime: stamp(date + "T17:00:00Z"),
                                      quantity: 1, price: Decimal(price))))
            XCTAssertEqual(try row(db).firstTrade, date)
            XCTAssertFalse(try row(db).ranges.isEmpty)
        }
    }

    func testSoldAndBackdatedAssetsAndFailureCooldown() throws {
        let db = try setupDatabase()
        XCTAssertTrue(try row(db, force: true).ranges.isEmpty)
        try trade(db, on: "2025-01-07T02:00:00Z")
        try trade(db, on: "2025-01-08T17:00:00Z", sell: true)
        XCTAssertTrue(try db.ledger().snapshot(at: friday).holdings.isEmpty)
        XCTAssertEqual(try row(db).ranges, [.init(from: "2025-01-06", through: "2025-01-10")])
        try db.storeHistory(asset: fund, prices: [:], source: nil, issue: "离线", at: friday, covered: [])
        XCTAssertTrue(try row(db).ranges.isEmpty)
        XCTAssertEqual(try row(db).issue, "离线")
        XCTAssertFalse(try row(db, force: true).ranges.isEmpty)
        XCTAssertFalse(try row(db, at: friday.addingTimeInterval(1801)).ranges.isEmpty)
        try trade(db, on: "2025-01-03T17:00:00Z")
        XCTAssertEqual(try row(db).ranges.first?.from, "2025-01-03")
        XCTAssertEqual(try db.rows("market_asset_snapshots").first?["history_status"], "error")
        XCTAssertNil(try db.rows("market_asset_snapshots").first?["history_fetched_at"])
    }

    func testCustomExclusionAcrossCacheStorageAndPlanning() throws {
        let db = try setupDatabase()
        let custom = LedgerAsset(id: UUID().uuidString.lowercased(), symbol: "HOME", name: "手工", assetType: "Custom", currency: "USD")
        try db.save(.createAsset(custom))
        try trade(db, on: "2025-01-03T17:00:00Z", item: custom)
        for date in ["2025-01-04T18:00:00Z", "2025-01-04T19:00:00Z", "2025-01-05T18:00:00Z", "2025-01-12T19:00:00Z"] {
            try db.execute("INSERT INTO custom_asset_prices(id,asset_id,price,recorded_at) VALUES (?,?,?,?)",
                           [UUID().uuidString, custom.id, "0", date])
        }
        try db.cache(quotes: [custom.id: .init(price: 999, date: friday, source: "test")], rates: [:], at: friday)
        XCTAssertThrowsError(try db.storeHistory(asset: custom, prices: ["2025-01-03": 1], source: "test", issue: nil, at: friday))
        let row = try XCTUnwrap(db.historyRows(at: friday, force: true).first { $0.id == custom.id })
        XCTAssertEqual(row.firstTrade, "2025-01-04")
        XCTAssertEqual(row.start, "2025-01-05")
        XCTAssertEqual(row.end, "2025-01-06")
        XCTAssertEqual(row.count, 2)
        XCTAssertTrue(row.ranges.isEmpty)
        XCTAssertTrue(try db.rows("market_asset_snapshots").isEmpty)
        XCTAssertEqual(try db.rows("custom_asset_prices").count, 4)
    }

    func testDailySampleAwaitingCloseAndStableOnReopen() throws {
        let db = try setupDatabase()
        try trade(db, on: "2025-01-10T16:00:00Z")
        let sample = stamp("2025-01-10T17:00:00Z")
        try db.cache(quotes: [fund.id: .init(price: 110, date: sample, source: "latest")], rates: [:], at: sample)
        XCTAssertTrue(try row(db, at: sample).ranges.isEmpty)
        XCTAssertEqual(try row(db).ranges, [.init(from: "2025-01-10", through: "2025-01-10")])
        let other = try LocalDatabase(url: url)
        try other.storeHistory(asset: fund, prices: ["2025-01-10": 111], source: "close", issue: nil, at: friday)
        try db.cache(quotes: [fund.id: .init(price: 108, date: sample.addingTimeInterval(60), source: "latest")], rates: [:], at: friday)
        let quote = try XCTUnwrap(db.ledger().quotes.first)
        XCTAssertEqual(quote.currentPrice, 108)
        XCTAssertEqual(quote.history["2025-01-10"], 111)
        XCTAssertEqual(quote.source, "latest")
        let saturday = friday.addingTimeInterval(24 * 3600)
        XCTAssertTrue(try row(other, at: saturday).ranges.isEmpty)
        let monday = friday.addingTimeInterval(3 * 24 * 3600)
        XCTAssertEqual(try row(other, at: monday).ranges, [.init(from: "2025-01-13", through: "2025-01-13")])
    }

    func testPartialAndFailedFetchKeepPriorPricesWithoutClaimingMissingEdges() throws {
        let db = try setupDatabase()
        try trade(db, on: "2025-01-06T17:00:00Z")
        let completed = HistoryRangeRequest(from: "2025-01-06", through: "2025-01-10")
        try db.storeHistory(asset: fund, prices: ["2025-01-07": 100, "2025-01-09": 101], source: "closing",
                            issue: "部分日期未取得", at: friday, covered: [completed])
        let later = friday.addingTimeInterval(1900)
        let data = try row(db, at: later)
        XCTAssertEqual(data.ranges, [.init(from: "2025-01-06", through: "2025-01-06"), .init(from: "2025-01-10", through: "2025-01-10")])
        XCTAssertEqual(data.count, 2)
        XCTAssertEqual(data.issue, "部分日期未取得")
        try db.storeHistory(asset: fund, prices: [:], source: nil, issue: "无网络", at: later)
        let previous = try row(db, at: later)
        XCTAssertEqual(previous.updated, friday)
        XCTAssertEqual(previous.source, "closing")
        XCTAssertEqual(try db.ledger().quotes.first?.history, ["2025-01-07": 100, "2025-01-09": 101])
        XCTAssertThrowsError(try db.storeHistory(asset: fund, prices: ["2025-02-30": 200], source: "bad", issue: nil, at: later))
        XCTAssertThrowsError(try db.storeHistory(asset: fund, prices: ["2025-01-10": -1], source: "bad", issue: nil, at: later))
        XCTAssertEqual(try row(db, force: true).ranges, [completed])
    }

    func testImportedGapAcrossWeekendConfirmedOnceWithBothNeighbors() throws {
        let db = try setupDatabase()
        try trade(db, on: "2025-01-03T17:00:00Z")
        let imported = #"{ "2025-01-03": 99, "2025-01-07": 102 }"#
        try db.execute("INSERT INTO market_asset_snapshots(asset_id,symbol,source,history) VALUES (?,?,?,?)",
                       [fund.id, fund.symbol, "import", imported])
        let tuesday = stamp("2025-01-07T23:00:00Z")
        let ranges = try row(db, at: tuesday).ranges
        XCTAssertEqual(ranges, [.init(from: "2025-01-03", through: "2025-01-07")])
        try db.storeHistory(asset: fund, prices: [:], source: nil, issue: "离线", at: tuesday)
        XCTAssertEqual(try db.rows("market_asset_snapshots").first?["history"], imported)
        try db.storeHistory(asset: fund, prices: ["2025-01-03": 99, "2025-01-07": 102], source: "test",
                            issue: nil, at: tuesday, covered: ranges)
        XCTAssertTrue(try row(db, at: tuesday.addingTimeInterval(1900)).ranges.isEmpty)
        XCTAssertEqual(try row(db).count, 2)
    }

    func testTimeZonesCutoffAndCryptoWeekends() throws {
        let utc = stamp("2025-07-03T01:00:00Z")
        XCTAssertEqual(HistoryDay.key(utc, asset: fund.historyInstrument), "2025-07-02")
        XCTAssertEqual(HistoryDay.settled(stamp("2025-07-03T20:25:00Z"), asset: fund.historyInstrument), "2025-07-03")
        let nav = MarketAsset(id: "nav", symbol: "000001", assetType: "FundCN", currency: "CNY")
        XCTAssertEqual(HistoryDay.settled(stamp("2025-07-03T11:00:00Z"), asset: nav), "2025-07-02")
        let coin = MarketAsset(id: "coin", symbol: "BTC-USD", assetType: "Crypto", currency: "USD")
        let sunday = stamp("2025-01-12T23:30:00Z")
        XCTAssertEqual(HistoryCoverage().requests(asset: coin, first: "2025-01-10", keys: ["2025-01-10"], now: sunday,
                                                   force: false, attempted: nil), [.init(from: "2025-01-11", through: "2025-01-11")])
    }
}

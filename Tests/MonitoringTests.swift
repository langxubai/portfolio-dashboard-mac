import XCTest
@testable import FinanceCore

final class MonitoringTests: XCTestCase {
    private let stock = MarketAsset(id: "x", symbol: "AAPL", assetType: "Stock", currency: "USD")
    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    private func sample(_ price: Decimal, secondsAgo: TimeInterval = 0) -> MarketQuote {
        MarketQuote(price: price, date: now.addingTimeInterval(-secondsAgo), source: "腾讯行情")
    }

    func testSupportedSymbolsAndCurrencyChecks() {
        func code(_ symbol: String, _ currency: String, kind: String = "Stock") -> MarketQuotes.Instrument? {
            MarketQuotes.instrument(MarketAsset(id: "x", symbol: symbol, assetType: kind, currency: currency))
        }
        XCTAssertEqual(code("aapl", "USD"), .tencent("usAAPL"))
        XCTAssertEqual(code("700.HK", "HKD"), .tencent("hk00700"))
        XCTAssertEqual(code("600519.SS", "CNY"), .tencent("sh600519"))
        XCTAssertEqual(code("000001.SZ", "CNY"), .tencent("sz000001"))
        XCTAssertEqual(code("000001", "CNY", kind: "FundCN"), .nav("000001"))
        XCTAssertEqual(code("btc-usd", "USD", kind: "Crypto"), .coinbase("BTC-USD"))
        XCTAssertNil(code("AAPL", "HKD"))
        XCTAssertNil(code("AAPL", "USD", kind: "Custom"))
        XCTAssertNil(code("AAPL,usTSLA", "USD"))
    }

    func testStockParsingValidatesInstrumentAndMarketZone() {
        var parts = [String](repeating: "", count: 36)
        parts[2] = "AAPL.OQ"
        parts[3] = "121.12"
        parts[30] = "2026-12-03 10:55:59"
        parts[35] = "USD"
        func parse() -> MarketQuote? {
            let text = "v_usAAPL=\"\(parts.joined(separator: "~"))\";"
            return MarketQuotes.parseStocks(text, requested: ["usAAPL"])[.tencent("usAAPL")]
        }
        XCTAssertEqual(parse()?.price, Decimal(string: "121.12"))
        XCTAssertEqual(parse()?.date, ISO8601DateFormatter().date(from: "2026-12-03T15:55:59Z"))
        parts[35] = "HKD"
        XCTAssertNil(parse())
        parts[35] = "USD"
        parts[2] = "OTHER"
        XCTAssertNil(parse())
        parts[2] = "AAPL"
        parts[3] = "120abc"
        XCTAssertNil(parse())
    }

    func testCryptoAndDailyFundParsing() throws {
        let crypto = Data(#"{"price":"100.12","time":"2026-12-03T15:56:18.184693844Z"}"#.utf8)
        let q = try XCTUnwrap(MarketQuotes.parseCrypto(crypto))
        XCTAssertTrue(MarketQuotes.isFresh(q, now: q.date.addingTimeInterval(300)))
        XCTAssertFalse(MarketQuotes.isFresh(q, now: q.date.addingTimeInterval(301)))
        let fund = Data(#"{"ErrCode":0,"Data":{"LSJZList":[{"DWJZ":"1.042","FSRQ":"2026-12-03"}]}}"#.utf8)
        let nav = try XCTUnwrap(MarketQuotes.parseFund(fund))
        XCTAssertEqual(nav.date, ISO8601DateFormatter().date(from: "2026-12-03T07:00:00Z"))
        XCTAssertTrue(MarketQuotes.isFresh(nav, now: nav.date.addingTimeInterval(8 * 3600)))
        XCTAssertFalse(MarketQuotes.isFresh(nav, now: nav.date.addingTimeInterval(9 * 3600)))
        XCTAssertNil(MarketQuotes.parseFund(Data("{}".utf8)))
    }

    func testOneShotOnlyDisarmsAfterAcceptanceIncludingRestart() throws {
        let rule = MonitorRule(asset: stock, kind: .priceAbove, threshold: 100)
        let config = MonitorSettings(enabled: true, rules: [rule])
        var engine = MonitorEngine(status: MonitorStatus())
        let q = sample(100)
        engine.record([stock.id: q], settings: config, now: now)
        XCTAssertTrue(engine.matches(rule, quote: q, settings: config, now: now))
        // Notification delivery failed: retrying the matching, still-fresh tick is allowed.
        XCTAssertTrue(engine.matches(rule, quote: q, settings: config, now: now.addingTimeInterval(60)))
        engine.accepted(rule, quote: q, at: now)
        let encoded = try JSONEncoder().encode(engine.status)
        let restarted = MonitorEngine(status: try JSONDecoder().decode(MonitorStatus.self, from: encoded))
        XCTAssertTrue(restarted.activeRules(in: config).isEmpty)
        XCTAssertFalse(restarted.matches(rule, quote: q, settings: config, now: now))
    }

    func testDisabledOldFutureAndOutOfOrderTicksCannotFire() {
        let rule = MonitorRule(asset: stock, kind: .priceBelow, threshold: 100)
        let settings = MonitorSettings(enabled: true, rules: [rule])
        var engine = MonitorEngine(status: MonitorStatus())
        let q = sample(110)
        engine.record([stock.id: q], settings: settings, now: now)
        for invalid in [sample(80, secondsAgo: 60), sample(80, secondsAgo: 1201),
                        sample(80, secondsAgo: -1), sample(0)] {
            engine.record([stock.id: invalid], settings: settings, now: now)
            XCTAssertFalse(engine.matches(rule, quote: invalid, settings: settings, now: now))
        }
        XCTAssertEqual(engine.status.quotes[stock.id], q)
        XCTAssertTrue(engine.activeRules(in: MonitorSettings(rules: [rule])).isEmpty)
        XCTAssertFalse(MarketQuotes.isFresh(q, now: now.addingTimeInterval(1201)))
    }

    func testWindowChangesRequireHistoryAndRespectCooldown() {
        let up = MonitorRule(asset: stock, kind: .percentUp, threshold: 5, windowMinutes: 60)
        let down = MonitorRule(asset: stock, kind: .percentDown, threshold: 5, windowMinutes: 60)
        let config = MonitorSettings(enabled: true, rules: [up, down])
        for (price, matching, other) in [(105, up, down), (95, down, up)] {
            var engine = MonitorEngine(status: MonitorStatus())
            let old = sample(100, secondsAgo: 3600)
            engine.record([stock.id: old], settings: config, now: old.date)
            XCTAssertFalse(engine.matches(matching, quote: old, settings: config, now: old.date))
            let q = sample(Decimal(price))
            engine.record([stock.id: q], settings: config, now: now)
            XCTAssertTrue(engine.matches(matching, quote: q, settings: config, now: now))
            XCTAssertFalse(engine.matches(other, quote: q, settings: config, now: now))
            engine.accepted(matching, quote: q, at: now)
            let next = sample(Decimal(price), secondsAgo: -60)
            engine.record([stock.id: next], settings: config, now: next.date)
            XCTAssertFalse(engine.matches(matching, quote: next, settings: config, now: next.date))
        }
    }

    func testLongSleepDoesNotInventBaselineAndDeletedRulesPurgeState() {
        let rule = MonitorRule(asset: stock, kind: .percentUp, threshold: 1, windowMinutes: 30)
        let config = MonitorSettings(enabled: true, rules: [rule])
        var engine = MonitorEngine(status: MonitorStatus())
        let old = sample(100, secondsAgo: 7200)
        engine.record([stock.id: old], settings: config, now: old.date)
        let q = sample(125)
        engine.record([stock.id: q], settings: config, now: now)
        XCTAssertFalse(engine.matches(rule, quote: q, settings: config, now: now))
        engine.accepted(rule, quote: q, at: now)
        engine.record([:], settings: MonitorSettings(enabled: true), now: now)
        XCTAssertTrue(engine.status.samples.isEmpty)
        XCTAssertTrue(engine.status.quotes.isEmpty)
        XCTAssertTrue(engine.status.lastTriggered.isEmpty)
    }
}

import Foundation
import XCTest
@testable import FinanceCore

final class LiveQuoteTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 2_000_000_000)

    private func quote(_ price: Decimal, _ time: Int, _ source: String) -> MarketQuote {
        MarketQuote(price: price, date: Date(timeIntervalSince1970: Double(time)), source: source)
    }

    private func parse(_ metadata: String, _ times: String = "[]", _ values: String = "[]") -> MarketQuote? {
        let json = """
        {"chart":{"result":[{"meta":{"symbol":"AAPL","currency":"USD",\(metadata)},
        "timestamp":\(times),"indicators":{"quote":[{"close":\(values)}]}}]}}
        """
        return MarketQuotes.parseIntraday(Data(json.utf8), symbol: "AAPL", currency: "USD", now: now)
    }

    func testLatestTradePreferredOverSameMinuteAndNeverUsesPreviousClose() {
        let result = parse(#""dataGranularity":"1m","regularMarketTime":1999999990,"regularMarketPrice":15.12,"previousClose":11"#,
                           "[1999999900,1999999990]", "[12,15.12000084]")
        XCTAssertEqual(result, quote(Decimal(string: "15.12")!, 1_999_999_990, "Yahoo 最新成交"))
        XCTAssertNil(parse(#""previousClose":11,"chartPreviousClose":10,"regularMarketPrice":19"#))
        XCTAssertNil(parse(#""dataGranularity":"1d""#, "[1999999000]", "[17]"))
    }

    func testExtendedSessionUsesMatchingPriceAndTimeAndSkipsEmptyBars() throws {
        let info = #""dataGranularity":"1m","regularMarketPrice":10,"regularMarketTime":1999980000,"currentTradingPeriod":{"pre":{"start":1999996000,"end":1999997000},"post":{"start":1999998000,"end":2000002000}}"#
        XCTAssertEqual(parse(info, "[1999996500,1999996600]", "[12,null]"), quote(12, 1_999_996_500, "Yahoo 盘前分钟"))
        let close = try XCTUnwrap(parse(info, "[1999998100,1999999940,1999999990,2000000060]", "[14,15,0,99]"))
        XCTAssertEqual(close, quote(15, 1_999_999_940, "Yahoo 盘后分钟"))
        XCTAssertTrue(MarketQuotes.isFresh(close, now: now))
        XCTAssertFalse(MarketQuotes.isFresh(close, now: now.addingTimeInterval(1200)))
        XCTAssertEqual(parse(info, "[1999999980,1999999990]", "[18]"), quote(10, 1_999_980_000, "Yahoo 最新成交"))
    }

    func testWrongMarketInvalidPriceAndFutureTimestampAreRejected() {
        let reply = Data(#"{"chart":{"result":[{"meta":{"symbol":"AAPL","currency":"USD","regularMarketPrice":10,"regularMarketTime":1999999990}}]}}"#.utf8)
        XCTAssertNil(MarketQuotes.parseIntraday(reply, symbol: "B", currency: "USD", now: now))
        XCTAssertNil(MarketQuotes.parseIntraday(reply, symbol: "AAPL", currency: "CNY", now: now))
        XCTAssertNil(parse(#""regularMarketTime":2000000001,"regularMarketPrice":15"#))
        XCTAssertNil(parse(#""regularMarketTime":1999999999,"regularMarketPrice":-1"#))
        XCTAssertNil(parse(#""dataGranularity":"1m""#, "[1999990000,2000000001]", "[null,77]"))
    }

    func testSourceChoiceIgnoresArrivalOrderAndPreventsFutureOrOlderReplacement() {
        let primary = quote(10, 1_999_999_900, "腾讯行情")
        let delayed = quote(8, 1_999_999_800, "Yahoo 最新成交")
        let minute = quote(11, 1_999_999_960, "Yahoo 分钟行情")
        let future = quote(99, 2_000_000_001, "腾讯行情")
        XCTAssertEqual(MarketQuotes.preferred(primary, minute, now: now), minute)
        XCTAssertEqual(MarketQuotes.preferred(minute, primary, now: now), minute)
        XCTAssertEqual(MarketQuotes.preferred(primary, delayed, now: now), primary)
        XCTAssertEqual(MarketQuotes.preferred(primary, future, now: now), primary)
        XCTAssertNil(MarketQuotes.preferred(nil, future, now: now))
        XCTAssertEqual(MarketQuotes.preferred(minute, quote(10, 1_999_999_960, "腾讯行情"), now: now)?.price, 10)
    }

    func testListedFundRoutingDoesNotChangeMonitoringOrOrdinaryNAV() {
        func instrument(_ symbol: String, _ type: String = "FundCN", _ currency: String = "CNY") -> MarketAsset {
            .init(id: "x", symbol: symbol, assetType: type, currency: currency)
        }
        for symbol in ["159915", "510300", "518880", "560010", "588000"] {
            let asset = instrument(symbol)
            XCTAssertTrue(MarketQuotes.isMainlandETF(asset))
            XCTAssertEqual(MarketQuotes.instrument(asset), .nav(symbol))
            XCTAssertEqual(MarketQuotes.instrument(asset, includeIntraday: true),
                           .tencent((symbol.hasPrefix("159") ? "sz" : "sh") + symbol))
        }
        for symbol in ["000001", "519000", "510301", "510303"] {
            XCTAssertFalse(MarketQuotes.isMainlandETF(instrument(symbol)))
            XCTAssertEqual(MarketQuotes.instrument(instrument(symbol), includeIntraday: true), .nav(symbol))
        }
        XCTAssertTrue(MarketQuotes.isMainlandETF(instrument("510300.SS", "ETF")))
        XCTAssertFalse(MarketQuotes.isMainlandETF(instrument("510300.SZ", "ETF")))
        XCTAssertFalse(MarketQuotes.isMainlandETF(instrument("159915", "FundCN", "USD")))
        XCTAssertFalse(MarketQuotes.supports(instrument("159915", "Custom"), includeIntraday: true))
        XCTAssertFalse(MarketQuotes.supports(instrument("AAPL,MSFT", "Stock", "USD"), includeIntraday: true))
        XCTAssertEqual(MarketQuotes.instrument(instrument("BRK-B", "Stock", "USD"), includeIntraday: true), .tencent("usBRK.B"))
        XCTAssertEqual(MarketQuotes.yahooSymbol("usBRK.B")?.symbol, "BRK-B")
        XCTAssertEqual(MarketQuotes.yahooSymbol("hk00700")?.symbol, "0700.HK")
        XCTAssertEqual(MarketQuotes.yahooSymbol("sh510300")?.symbol, "510300.SS")
        XCTAssertEqual(MarketQuotes.yahooSymbol("sz159915")?.currency, "CNY")
    }

    func testTencentShareClassAndMarketTimeUseCurrentPrice() {
        var parts = [String](repeating: "", count: 36)
        parts[2] = "BRK.B.N"
        parts[3] = "19"
        parts[4] = "13"
        parts[30] = "2026-12-08 11:11:59"
        parts[35] = "USD"
        let text = "v_usBRK.B=\"\(parts.joined(separator: "~"))\";"
        let sample = MarketQuotes.parseStocks(text, requested: ["usBRK.B"])[.tencent("usBRK.B")]
        XCTAssertEqual(sample?.price, 19)
        XCTAssertEqual(sample?.date, ISO8601DateFormatter().date(from: "2026-12-08T16:11:59Z"))
        XCTAssertTrue(MarketQuotes.parseStocks(text, requested: ["usBRK"]).isEmpty)

        var hk = [String](repeating: "", count: 76)
        hk[2] = "00700"
        hk[3] = "100"
        hk[30] = "2026/12/08 10:15:33"
        hk[75] = "USD"
        let otherCounter = "v_hk00700=\"\(hk.joined(separator: "~"))\";"
        XCTAssertTrue(MarketQuotes.parseStocks(otherCounter, requested: ["hk00700"]).isEmpty)
    }
}

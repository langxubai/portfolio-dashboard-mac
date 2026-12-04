import Foundation
import XCTest
@testable import FinanceCore

final class AssetSearchTests: XCTestCase {
    func testBitcoinAndSameTickerETFStaySeparate() throws {
        let product = Data(#"{"id":"BTC-USD","status":"online","base_currency":"BTC","quote_currency":"USD"}"#.utf8)
        let listing = Data(#"{"id":"BTC","name":"Bitcoin","details":{"type":"crypto"}}"#.utf8)
        let rows = try QuoteSearch.decodeCoinbase(product: product, listing: listing, base: "BTC")
        XCTAssertTrue(try QuoteSearch.decodeCoinbase(product: product, listing: listing, base: "ETH").isEmpty)
        let etf = AssetMatch(symbol: "BTC", name: "Grayscale", assetType: "ETF", currency: "USD",
                             market: "美股", source: "东方财富")
        let matches = try AssetSearch.ranked([etf] + rows, terms: .init("btc"))
        XCTAssertEqual(matches.map(\.id), ["BTC-USD", "BTC"])
        XCTAssertEqual(matches.map(\.assetType), ["Crypto", "ETF"])
    }

    func testTencentEscapedNamesAndUnsupportedRows() throws {
        let data = Data(#"v_hint="sh~000001~\u4e0a\u8bc1~sz~ZS^sz~000001~\u5e73\u5b89\u94f6\u884c~payh~GP-A^jj~000001~华夏成长~hxcz~KJ^sh~513050~中概互联ETF~zg~QDII-ETF^hk~00700~腾讯控股~tx~GP^hk~80700~腾讯控股R~tx~GP^us~nvda.oq~英伟达~ywd~GP^jj~000044~美元现汇~xx~KJ";"#.utf8)
        let rows = try QuoteSearch.decodeTencent(data)
        XCTAssertEqual(rows.map(\.symbol), ["000001.SZ", "000001", "513050.SS", "0700.HK", "NVDA"])
        XCTAssertEqual(rows.first?.name, "平安银行")
        XCTAssertEqual(rows.map(\.assetType), ["Stock", "FundCN", "ETF", "Stock", "Stock"])
        XCTAssertTrue(try QuoteSearch.decodeTencent(Data(#"v_hint="N";"#.utf8)).isEmpty)
        XCTAssertThrowsError(try QuoteSearch.decodeTencent(Data("not a response".utf8)))
    }

    func testYahooMarketsAndCurrencyChecks() throws {
        let data = Data(#"""
        {"quotes":[
        {"symbol":"BTC-USD","quoteType":"CRYPTOCURRENCY","exchange":"CCC","shortname":"Bitcoin USD"},
        {"symbol":"EURUSD=X","quoteType":"CURRENCY","exchange":"CCY","shortname":"EUR/USD"},
        {"symbol":"VOO","quoteType":"ETF","exchange":"PCX","longname":"Vanguard S&P 500 ETF"},
        {"symbol":"MSFT","quoteType":"EQUITY","exchange":"NMS","shortname":"Microsoft"},
        {"symbol":"000001.SZ","quoteType":"EQUITY","exchange":"SHZ","shortname":"Ping An"},
        {"symbol":"9988.HK","quoteType":"EQUITY","exchange":"HKG","shortname":"BABA"},
        {"symbol":"9188.HK","quoteType":"ETF","exchange":"HKG","shortname":"Fund-U"},
        {"symbol":"80700.HK","quoteType":"EQUITY","exchange":"HKG","shortname":"Tencent"},
        {"symbol":"AAPL.TO","quoteType":"EQUITY","exchange":"TOR","shortname":"Apple"},
        {"symbol":"AAPL","quoteType":"EQUITY","exchange":"NMS","shortname":"Conflict","currency":"EUR"},
        {"symbol":"^IXIC","quoteType":"INDEX","exchange":"NIM","shortname":"NASDAQ"},
        {"symbol":"OTHER"}]}
        """#.utf8)
        let rows = try QuoteSearch.decodeYahoo(data)
        XCTAssertEqual(rows.map(\.assetType), ["Crypto", "Forex", "ETF", "Stock", "Stock", "Stock"])
        XCTAssertEqual(rows.map(\.currency), ["USD", "USD", "USD", "USD", "CNY", "HKD"])
        XCTAssertThrowsError(try QuoteSearch.decodeYahoo(Data("{}".utf8)))
    }

    func testNormalizeQualifiedSymbolsAndKeepListingsDistinct() throws {
        XCTAssertThrowsError(try AssetSearch.Terms(" "))
        XCTAssertThrowsError(try AssetSearch.Terms(String(repeating: "a", count: 81)))
        XCTAssertEqual(try AssetSearch.Terms(" hk700 ").global, "0700.HK")
        XCTAssertEqual(try AssetSearch.Terms("0700.hk").local, "00700")
        XCTAssertEqual(try AssetSearch.Terms("sh600519").global, "600519.SS")
        XCTAssertEqual(try AssetSearch.Terms("600519.sh").local, "600519")
        XCTAssertEqual(try AssetSearch.Terms("比特币").global, "BTC-USD")
        let rows = [
            AssetMatch(symbol: "000001.SZ", name: "平安银行", assetType: "Stock", currency: "CNY", market: "深圳", source: "腾讯"),
            AssetMatch(symbol: "000001", name: "华夏成长", assetType: "FundCN", currency: "CNY", market: "场外", source: "东方财富"),
            AssetMatch(symbol: "000001.SZ", name: "Ping An", assetType: "Stock", currency: "CNY", market: "深圳", source: "Yahoo Finance")
        ]
        for input in [rows, Array(rows.reversed())] {
            XCTAssertEqual(try AssetSearch.ranked(input, terms: .init("000001")).map(\.name), ["华夏成长", "平安银行"])
            XCTAssertEqual(try AssetSearch.ranked(input, terms: .init("sz000001")).map(\.name), ["平安银行"])
        }
    }

    func testFallbackUsesOnlyPublicSearchTerm() async throws {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [PublicSearchStub.self]
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }
        let rows = try await AssetSearch.collect(.init("腾讯控股"), session: session)
        XCTAssertEqual(rows.map(\.symbol), ["0700.HK"])
        do {
            _ = try await AssetSearch.collect(.init("failed"), session: session)
            XCTFail("All providers failed")
        } catch AssetSearch.Issue.unavailable {}
    }
}

private final class PublicSearchStub: URLProtocol {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        XCTAssertEqual(request.httpMethod, "GET")
        XCTAssertNil(request.value(forHTTPHeaderField: "apikey"))
        XCTAssertNil(request.value(forHTTPHeaderField: "Authorization"))
        XCTAssertNil(request.httpBody)
        let url = request.url!
        let params = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
        let term = params.first(where: { ["q", "input"].contains($0.name) })?.value
        XCTAssertTrue(["腾讯控股", "failed"].contains(term ?? ""))
        guard url.host == "smartbox.gtimg.cn" && term == "腾讯控股" else {
            client?.urlProtocol(self, didFailWithError: URLError(.timedOut))
            return
        }
        client?.urlProtocol(self, didReceive: HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil,
                                                              headerFields: nil)!, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(#"v_hint="hk~00700~腾讯控股~tx~GP""#.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

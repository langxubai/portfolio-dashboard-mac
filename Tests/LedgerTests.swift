import XCTest
@testable import FinanceCore

final class LedgerTests: XCTestCase {
    let start = LedgerDates.parse("2026-11-01")!
    var finish: Date { start.addingTimeInterval(2 * 86400) }
    let account = LedgerData.Account(id: "one", name: "账户")
    let equity = LedgerData.Asset(id: "a", symbol: "STK", name: "股票", assetType: "Stock", currency: "CNY")

    func trade(_ day: Int, _ kind: String, _ qty: Decimal, _ price: Decimal,
               asset: String = "a") -> LedgerData.Trade {
        .init(id: "\(asset)-\(day)", accountId: "one", assetId: asset, tradeType: kind,
              tradeTime: start.addingTimeInterval(Double(day * 86400)), price: price, quantity: qty)
    }

    func testPartialSaleDepositAndExitDoNotBecomePerformance() throws {
        let quote = LedgerData.Quote(assetId: "a", source: "sample", currentPrice: 15, quoteStatus: "ok",
                                     quoteAsOf: "2026-11-03", quoteFetchedAt: finish,
                                     history: ["2026-11-01": 10, "2026-11-02": 15], historyStatus: "ok")
        let orders = [trade(0,"BUY",10,10), trade(1,"SELL",5,15), trade(2,"BUY",10,15)]
        let data = LedgerData(accounts: [account], assets: [equity], trades: orders, manual: [],
                              quotes: [quote], rates: []).snapshot(at: finish)
        XCTAssertEqual(data.holdings.first?.quantity, 15)
        XCTAssertEqual(data.holdings.first?.valueCNY, 225)
        XCTAssertEqual(data.holdings.first?.averageCost, Decimal(200) / 15)
        XCTAssertEqual(data.performance.map(\.valueCNY), [100, 75, 225])
        XCTAssertEqual(try XCTUnwrap(data.performance.last).returnPct, 50, accuracy: 0.00001)
        let sold = LedgerData(accounts: [account], assets: [equity],
                              trades: orders + [trade(2, "SELL", 15, 15)], manual: [],
                              quotes: [quote], rates: []).snapshot(at: finish)
        XCTAssertTrue(sold.holdings.isEmpty)
        XCTAssertEqual(try XCTUnwrap(sold.performance.last).returnPct, 50, accuracy: 0.00001)
    }

    func testMissingRateAndUnpricedHoldingAreNotZero() {
        let other = LedgerData.Asset(id: "b", symbol: "ABC", name: "港股", assetType: "Stock", currency: "HKD")
        let old = LedgerData.Quote(assetId: "b", source: "test", currentPrice: 12, quoteStatus: "error",
                                   quoteAsOf: nil, quoteFetchedAt: start, history: [:], historyStatus: "pending")
        let data = LedgerData(accounts: [account], assets: [equity, other],
                              trades: [trade(0,"BUY",10,1), trade(0,"BUY",5,12,asset:"b")],
                              manual: [], quotes: [old], rates: []).snapshot(at: finish)
        XCTAssertEqual(data.holdings.count, 2)
        XCTAssertTrue(data.holdings.allSatisfy { $0.valueCNY == nil && $0.stale })
        XCTAssertNil(data.holdings.first { $0.assetID == "a" }?.price)
        XCTAssertNil(data.holdings.first { $0.assetID == "b" }?.fxToCNY)
        XCTAssertTrue(data.performance.isEmpty)
        XCTAssertFalse(data.warnings.isEmpty)
    }

    func testCustomPricesUseAssetIdentityAndNewestManualPrice() {
        let assets = ["a","b"].map {
            LedgerData.Asset(id: $0, symbol: "same", name: $0, assetType: "Custom", currency: "HKD")
        }
        let manual: [LedgerData.Manual] = [
            .init(id: "1", assetId: "a", price: 10, recordedAt: start),
            .init(id: "2", assetId: "b", price: 30, recordedAt: start),
            .init(id: "3", assetId: "a", price: 20, recordedAt: finish)
        ]
        let rate = LedgerData.Rate(pair: "HKD/CNY", targetCurrency: "HKD", baseCurrency: "CNY",
                                   rate: 0.9, status: "ok", asOf: "2026-11-02")
        let data = LedgerData(accounts: [account], assets: assets,
                              trades: [trade(0,"BUY",1,10), trade(0,"BUY",1,30,asset:"b")],
                              manual: manual, quotes: [], rates: [rate]).snapshot(at: finish)
        XCTAssertEqual(data.holdings.compactMap(\.valueCNY), [27,18])
        XCTAssertEqual(data.performance.last?.valueCNY, 45)
        XCTAssertEqual(data.holdings.last?.pnlCNY, 9)
    }

    func testDemoAndDates() {
        let data = PortfolioLoader.demo()
        XCTAssertEqual(data.holdings.count, 6)
        XCTAssertTrue(data.performance.count > 360)
        XCTAssertTrue(data.warnings.isEmpty)
        XCTAssertNotNil(LedgerDates.parse("2026-11-02T19:11:11.345672+00:00"))
        XCTAssertEqual(LedgerDates.parse("2026-11-01T08:00:00+08:00"), start)
    }

    func testPagingAndSafeConfiguration() async throws {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.protocolClasses = [LedgerHTTPStub.self]
        let session = URLSession(configuration: cfg)
        defer { session.invalidateAndCancel() }
        XCTAssertThrowsError(try LedgerReader(config: .init(baseURL: URL(string: "http://example.invalid")!,
                                                           key: "sample"), session: session))
        let reader = try LedgerReader(config: .init(baseURL: URL(string: "https://example.invalid")!,
                                                  key: "sb_secret_dummy"), session: session)
        let rows: [LedgerData.Account] = try await reader.read("accounts", fields: "id,name")
        XCTAssertEqual(rows.map(\.id), ["a","b"])
        do {
            let _: [LedgerData.Account] = try await reader.read("denied", fields: "id,name")
            XCTFail("Access failure was not surfaced")
        } catch LedgerIssue.access { }
    }
}

private final class LedgerHTTPStub: URLProtocol {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}
    override func startLoading() {
        let url = request.url!
        let offset = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?
            .first { $0.name == "offset" }?.value
        XCTAssertEqual(request.httpMethod, "GET")
        XCTAssertEqual(request.value(forHTTPHeaderField: "apikey"), "sb_secret_dummy")
        XCTAssertNil(request.value(forHTTPHeaderField: "Authorization"))
        XCTAssertFalse(url.absoluteString.contains("sb_secret"))
        XCTAssertTrue(url.path.hasPrefix("/rest/v1/"))
        let code = url.lastPathComponent == "denied" ? 403 : 206
        let index = offset == "0" ? 0 : 1
        let response = HTTPURLResponse(url: url, statusCode: code, httpVersion: nil,
                                      headerFields: ["Content-Range": "\(index)-\(index)/2"])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        let id = index == 0 ? "a" : "b"
        client?.urlProtocol(self, didLoad: Data("[{\"id\":\"\(id)\",\"name\":\"test\"}]".utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
}

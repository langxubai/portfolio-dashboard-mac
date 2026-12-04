import Foundation
import XCTest
@testable import FinanceCore

final class HistoryProviderTests: XCTestCase {
    private func instrument(_ symbol: String, type: String = "Stock", currency: String = "USD") -> MarketAsset {
        MarketAsset(id: "private-id", symbol: symbol, assetType: type, currency: currency)
    }

    func testRejectsCustomUnsupportedCurrencyAndBadDatesBeforeAnyRequest() async {
        for (asset, start) in [(instrument("AAPL", type: "Custom"), "2025-01-01"),
                               (instrument("AAPL", currency: "HKD"), "2025-01-01"),
                               (instrument("000001", type: "FundCN"), "2025-01-01"),
                               (instrument("AAPL"), "2025-02-29"), (instrument("AAPL"), "2026-01-01")] {
            do {
                _ = try await HistoryProvider.fetch(asset, from: start, through: "2025-12-01") { _ in
                    XCTFail("Should have rejected before any request")
                    return Data()
                }
                XCTFail("Unusable market request")
            } catch { XCTAssertTrue(error is HistoryProvider.Failure) }
        }
    }

    func testUSExchangeSuffixCloseColumnInclusiveCrossYearChunks() async throws {
        var requests = [String]()
        let result = try await HistoryProvider.fetch(instrument("VOO", type: "ETF"), from: "2024-01-01", through: "2025-01-06") { request in
            let url = try XCTUnwrap(request.url?.absoluteString)
            requests.append(url)
            XCTAssertFalse(url.contains("private-id"))
            if requests.count == 1 {
                var fields = Array(repeating: "", count: 40)
                fields[2] = "VOO.AM"
                fields[35] = "USD"
                return Data(("v_usVOO=\"" + fields.joined(separator: "~") + "\";").utf8)
            }
            let day = requests.count == 2 ? "2024-12-31" : "2025-01-06"
            return Data(#"{"code":0,"data":{"usVOO.AM":{"day":[["\#(day)","100","102.121","103","96","2",{"cqr":"ignored"}]]}}}"#.utf8)
        }
        XCTAssertEqual(requests.count, 3)
        XCTAssertTrue(requests[1].contains("usVOO.AM,day,2024-01-01,2024-12-31,640,"))
        XCTAssertTrue(requests[2].contains("usVOO.AM,day,2025-01-01,2025-01-06,640,"))
        XCTAssertEqual(result.prices.count, 2)
        XCTAssertEqual(result.prices["2025-01-06"], Decimal(string: "102.121"))
    }

    func testEmptyWeekendAndIncompleteSecondPageNeverReportedAsSuccess() async {
        for begin in ["2025-01-04", "2024-01-01"] {
            do {
                _ = try await HistoryProvider.fetch(instrument("600519.SS", currency: "CNY"),
                                                    from: begin, through: "2025-01-05") { request in
                    let url = try XCTUnwrap(request.url?.absoluteString)
                    if url.contains("2024-01-01") {
                        return Data(#"{"code":0,"data":{"sh600519":{"day":[["2024-01-03","10","12"]]}}}"#.utf8)
                    }
                    if begin == "2025-01-04" {
                        return Data(#"{"code":0,"data":{"sh600519":{"day":[]}}}"#.utf8)
                    }
                    throw URLError(.timedOut)
                }
                XCTFail("No partial or synthetic observations")
            } catch { XCTAssertTrue(error is HistoryProvider.Failure) }
        }
    }

    func testYahooFallbackValidatesCodeCurrencyAndExchangeDate() async throws {
        for currency in ["HKD", "USD"] {
            do {
                let download = try await HistoryProvider.fetch(instrument("00700.HK", currency: "HKD"),
                                                               from: "2025-01-02", through: "2025-01-04") { request in
                    let url = try XCTUnwrap(request.url)
                    if url.host == "web.ifzq.gtimg.cn" { throw URLError(.timedOut) }
                    XCTAssertTrue(url.path.hasSuffix("/0700.HK"))
                    // Jan 1, 16:00 UTC is midnight Jan 2 in Hong Kong.
                    return Data(#"{"chart":{"result":[{"meta":{"currency":"\#(currency)","symbol":"0700.HK","exchangeTimezoneName":"Asia/Hong_Kong"},"timestamp":[1735747200,1735833600],"indicators":{"quote":[{"close":[401.5,null]}]}}]}}"#.utf8)
                }
                XCTAssertEqual(currency, "HKD")
                XCTAssertEqual(download.prices, ["2025-01-02": Decimal(string: "401.5")!])
            } catch {
                if currency == "HKD" { throw error }
            }
        }
    }

    func testFundPagesUseReportedPageSizeAndUnitNAV() async throws {
        let asset = instrument("000001", type: "FundCN", currency: "CNY")
        var n = 0
        let data = try await HistoryProvider.fetch(asset, from: "2025-01-01", through: "2025-01-06") { request in
            n += 1
            XCTAssertTrue(request.url!.absoluteString.contains("pageIndex=\(n)"))
            let date = n == 1 ? "2025-01-06" : "2025-01-03"
            return Data(#"{"ErrCode":0,"PageIndex":\#(n),"PageSize":1,"TotalCount":2,"Data":{"LSJZList":[{"FSRQ":"\#(date)","DWJZ":"1.0123","LJJZ":"5.5"}]}}"#.utf8)
        }
        XCTAssertEqual(n, 2)
        XCTAssertEqual(data.prices["2025-01-03"], Decimal(string: "1.0123"))
    }

    func testFundTrendUsesShanghaiDateAndRejectsUnrelatedScript() async throws {
        let asset = instrument("000001", type: "FundCN", currency: "CNY")
        let data = try await HistoryProvider.fetch(asset, from: "2024-01-01", through: "2025-01-02") { _ in
            Data(#"var fS_code = "000001";var Data_netWorthTrend = [{"x":1735747200000,"y":2.1},{"x":1735833600000,"y":22}];alert("ignore me");"#.utf8)
        }
        XCTAssertEqual(data.prices, ["2025-01-02": Decimal(string: "2.1")!])
        do {
            _ = try await HistoryProvider.fetch(asset, from: "2024-01-01", through: "2025-01-02") { _ in
                Data(#"var fS_code = "000002";var Data_netWorthTrend = [{"x":1735747200000,"y":2.1}];"#.utf8)
            }
            XCTFail("Wrong symbol")
        } catch { XCTAssertTrue(error is HistoryProvider.Failure) }
    }

    func testCoinbaseCloseAndRangeClipping() async throws {
        let asset = instrument("BTC-USD", type: "Crypto")
        let data = try await HistoryProvider.fetch(asset, from: "2025-01-01", through: "2025-01-01") { request in
            XCTAssertTrue(request.url!.absoluteString.contains("granularity=86400"))
            return Data("[[1735776000,2,4,3,8,5],[1735689600,1,3,4,5,6],[1735603200,1,2,3,99,0]]".utf8)
        }
        XCTAssertEqual(data.prices, ["2025-01-01":5])
    }
}

import Foundation
import XCTest
@testable import FinanceCore

final class ChinaSearchTests: XCTestCase {
    // Minimal projections of real Eastmoney suggestions. No network required.
    private func matches(_ fields: [[String]]) throws -> [AssetMatch] {
        let rows = fields.map { Dictionary(uniqueKeysWithValues: zip(["Code", "Name", "Classify", "MktNum", "TypeUS"], $0)) }
        let payload = try JSONSerialization.data(withJSONObject: ["QuotationCodeTable": ["Status": 0, "Data": rows]])
        return try ChinaSearch.matches(in: payload)
    }

    func testEquityFundAndIndexWithSameCode() throws {
        let results = try matches([
            ["000001", "平安银行", "AStock", "0", "6"],
            ["000001", "上证指数", "Index", "1", "1"],
            ["000001", "华夏成长混合", "OTCFUND", "150", "2"],
            ["600519", "贵州茅台", "AStock", "1", "2"]
        ])
        XCTAssertEqual(results.map(\.symbol), ["000001.SZ", "000001", "600519.SS"])
        XCTAssertEqual(results.map(\.assetType), ["Stock", "FundCN", "Stock"])
        XCTAssertTrue(results.allSatisfy { $0.currency == "CNY" })
    }

    func testExchangeAndNAVListings() throws {
        let results = try matches([
            ["510300", "沪深300ETF华泰柏瑞", "Fund", "1", "9"],
            ["159915", "创业板ETF易方达", "Fund", "0", "10"],
            ["159915", "创业板ETF易方达", "OTCFUND", "150", "7"],
            ["160706", "嘉实沪深300ETF联接A", "OTCFUND", "150", "7"],
            ["519674", "银河创新", "Fund", "1", "9"],
            ["519674", "银河创新成长混合A", "OTCFUND", "150", "2"],
            ["501018", "南方原油LOF", "Fund", "1", "9"],
            ["000044", "嘉实美国成长股票美元现汇", "OTCFUND", "150", "6"]
        ])
        XCTAssertEqual(results.map(\.symbol), ["510300.SS", "159915.SZ", "160706", "519674", "501018.SS"])
        XCTAssertEqual(results.map(\.assetType), ["ETF", "ETF", "FundCN", "FundCN", "Fund"])
    }

    func testHongKongCountersUSListingsAndUnsupportedRows() throws {
        let results = try matches([
            ["00700", "腾讯控股", "HK", "116", "3"], ["80700", "腾讯控股-R", "HK", "116", "3"],
            ["02800", "盈富基金", "HK", "116", "1"], ["09188", "华夏沪深三百-U", "HK", "116", "1"],
            ["09888", "百度集团-W", "HK", "116", "3"], ["05593", "BABA N3411B", "HK", "116", "2"],
            ["AAPL", "苹果", "UsStock", "105", "1"], ["AAPL22", "Apple Notes", "UsStock", "105", "6"],
            ["VOO", "标普500ETF-Vanguard", "UsStock", "107", "5"], ["APC", "苹果", "XETR", "185", "0"],
            ["000001", "混淆市场", "AStock", "150", "1"], ["", "空代码", "UsStock", "105", "1"]
        ])
        XCTAssertEqual(results.map(\.symbol), ["0700.HK", "2800.HK", "9888.HK", "AAPL", "VOO"])
        XCTAssertEqual(results.map(\.assetType), ["Stock", "ETF", "Stock", "Stock", "ETF"])
        XCTAssertEqual(results.map(\.currency), ["HKD", "HKD", "HKD", "USD", "USD"])
    }

    func testEmptySearchDiffersFromBrokenResponse() throws {
        let empty = Data(#"{"QuotationCodeTable":{"Data":null,"Status":0,"TotalCount":0}}"#.utf8)
        XCTAssertTrue(try ChinaSearch.matches(in: empty).isEmpty)
        XCTAssertThrowsError(try ChinaSearch.matches(in: Data("{}".utf8)))
        XCTAssertThrowsError(try ChinaSearch.matches(in: Data(#"{"QuotationCodeTable":{"Status":1,"Data":[]}}"#.utf8)))
    }
}

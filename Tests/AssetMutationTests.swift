import XCTest
@testable import FinanceCore

final class AssetMutationTests: XCTestCase {
    private func asset(_ symbol: String, type: String = "Stock", currency: String = "USD",
                       name: String = "测试") -> LedgerAsset {
        .init(id: UUID().uuidString.lowercased(), symbol: symbol, name: name, assetType: type, currency: currency)
    }

    func testAliasesAndMarketMapping() {
        let pairs: [(String, String, String, String, MarketQuotes.Instrument)] = [
            ("  msft  ", "MSFT", "Stock", "USD", .tencent("usMSFT")),
            ("00700.hk", "0700.HK", "Stock", "HKD", .tencent("hk00700")),
            ("12345.HK", "12345.HK", "Stock", "HKD", .tencent("hk12345")),
            ("510300.sh", "510300.SS", "ETF", "CNY", .tencent("sh510300")),
            ("000001.sz", "000001.SZ", "Stock", "CNY", .tencent("sz000001")),
            ("000001", "000001", "FundCN", "CNY", .nav("000001")),
            ("btc-usd", "BTC-USD", "Crypto", "USD", .coinbase("BTC-USD"))
        ]
        for (raw, wanted, kind, currency, feed) in pairs {
            let symbol = LedgerAsset.canonicalSymbol(raw)
            XCTAssertEqual(symbol, wanted)
            XCTAssertEqual(LedgerAsset.canonicalSymbol(symbol), symbol)
            XCTAssertEqual(MarketQuotes.instrument(.init(id: "x", symbol: symbol, assetType: kind, currency: currency)), feed)
        }
        XCTAssertEqual(LedgerAsset.canonicalSymbol("abc.sh"), "ABC.SH")
    }

    func testLegacyDuplicatesDoNotRewriteRowsOrConflateMarkets() throws {
        let rows = [asset("00700.HK"), asset("510300.SH"), asset("aapl"), asset("000001", type: "FundCN")]
        for symbol in ["0700.HK", "510300.SS", "AAPL", "000001"] {
            XCTAssertThrowsError(try asset(symbol).validateCreation(existing: rows))
        }
        XCTAssertNoThrow(try asset("000001.SZ", currency: "CNY").validateCreation(existing: rows))
        XCTAssertEqual(rows.map(\.symbol), ["00700.HK", "510300.SH", "aapl", "000001"])
    }

    func testAssetFieldValidation() throws {
        for kind in ["Stock", "Crypto", "Fund", "ETF", "Forex", "Custom", "FundCN"] {
            try asset(kind == "FundCN" ? "001234" : "CODE", type: kind, currency: "CNY").validateCreation(existing: [])
        }
        for item in [asset(""), asset(" X"), asset("X\nY"), asset(String(repeating: "A", count: 51)),
                     asset("X", name: ""), asset("X", name: String(repeating: "名", count: 256)),
                     asset("X", currency: "us"), asset("X", currency: "123"), asset("X", type: "Unknown"),
                     asset("12345", type: "FundCN"), asset("1234AA", type: "FundCN")] {
            XCTAssertThrowsError(try item.validateCreation(existing: []))
        }
    }

    func testAddToDemoThenRecordTrade() throws {
        var ledger = PortfolioLoader.demoLedger()
        let now = Date()
        let before = ledger.snapshot(at: now)
        let entry = asset("MSFT")
        let change = LedgerChange.createAsset(entry)
        XCTAssertEqual(try JSONDecoder().decode(LedgerChange.self, from: JSONEncoder().encode(change)), change)
        try ledger.apply(change, at: now)
        let updated = ledger.snapshot(at: now)
        XCTAssertEqual(updated.assets.count, before.assets.count + 1)
        XCTAssertTrue(updated.assets.contains(entry))
        XCTAssertEqual(updated.holdings.count, before.holdings.count)
        XCTAssertThrowsError(try ledger.apply(change, at: now))
        let account = try XCTUnwrap(updated.accounts.first)
        try ledger.apply(.record(.init(id: "trade", accountID: account.id, assetID: entry.id, tradeType: "BUY",
                                       tradeTime: now, quantity: 2, price: 100)), at: now)
        XCTAssertEqual(ledger.snapshot(at: now).holdings.first { $0.assetID == entry.id }?.quantity, 2)
        XCTAssertFalse(PortfolioLoader.demo().assets.contains(entry))
    }
}

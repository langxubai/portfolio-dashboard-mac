import XCTest
@testable import FinanceCore

final class HistorySyncTests: XCTestCase {
    func testMixedSyncPreservesManualAndFailedPricesAndAllowsTargetedRetry() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let url = folder.appendingPathComponent("sync.sqlite3")
        let db = try LocalDatabase(url: url)
        addTeardownBlock { try FileManager.default.removeItem(at: folder) }
        let thursday = try XCTUnwrap(LedgerDates.parse("2025-01-09T23:00:00Z"))
        let friday = try XCTUnwrap(LedgerDates.parse("2025-01-10T23:00:00Z"))
        let account = LedgerAccount(id: UUID().uuidString.lowercased(), name: "模拟账户", currency: "USD")
        try db.save(.createAccount(account))
        func buy(_ symbol: String, type: String) throws -> LedgerAsset {
            let asset = LedgerAsset(id: UUID().uuidString.lowercased(), symbol: symbol, name: symbol,
                                    assetType: type, currency: "USD")
            try db.save(.createAsset(asset))
            try db.save(.record(.init(id: UUID().uuidString.lowercased(), accountID: account.id, assetID: asset.id,
                                      tradeType: "BUY", tradeTime: thursday.addingTimeInterval(-6 * 3600),
                                      quantity: 1, price: 100)))
            return asset
        }
        let sold = try buy("VOO", type: "ETF")
        let held = try buy("AAPL", type: "Stock")
        let custom = try buy("MSFT", type: "Custom") // A valid ticker must still be excluded.
        try db.save(.record(.init(id: UUID().uuidString.lowercased(), accountID: account.id, assetID: sold.id,
                                  tradeType: "SELL", tradeTime: friday.addingTimeInterval(-6 * 3600),
                                  quantity: 1, price: 101)))
        try db.applyManualPrice(.init(asset: custom, action: .add(day: thursday, price: "8.5")), now: friday)
        try db.storeHistory(asset: held, prices: ["2025-01-09": 90], source: "旧行情", issue: nil, at: thursday)

        let first = try await HistorySync.run(url: url, at: friday, fetch: { item, from, through in
            XCTAssertEqual(through, "2025-01-10")
            if item.id == held.id {
                XCTAssertEqual(from, "2025-01-10")
                throw HistoryProvider.Failure.unavailable
            }
            XCTAssertEqual(item.id, sold.id)
            XCTAssertEqual(from, "2025-01-09")
            return HistoryDownload(prices: ["2025-01-09": 100, "2025-01-10": 101], source: "模拟日价")
        })
        XCTAssertEqual(first.total, 2)
        XCTAssertEqual(first.completed, 2)
        XCTAssertEqual(first.failures, 1)
        XCTAssertEqual(first.received, 2)
        let quotes = try db.ledger().quotes
        XCTAssertEqual(quotes.first { $0.id == sold.id }?.history, ["2025-01-09": 100, "2025-01-10": 101])
        XCTAssertEqual(quotes.first { $0.id == held.id }?.history, ["2025-01-09": 90])
        XCTAssertEqual(quotes.first { $0.id == held.id }?.historyStatus, "error")

        let unexpected: HistorySync.Fetch = { _, _, _ in
            XCTFail("冷却期内和指定自定义资产时都不应联网")
            throw HistoryProvider.Failure.unavailable
        }
        let automatic = try await HistorySync.run(url: url, at: friday, fetch: unexpected)
        XCTAssertEqual(automatic.total, 0)
        let manual = try await HistorySync.run(url: url, only: custom.id, force: true, at: friday, fetch: unexpected)
        XCTAssertEqual(manual.total, 0)
        let retry = try await HistorySync.run(url: url, only: held.id, force: true, at: friday, fetch: { item, from, through in
            XCTAssertEqual(item.id, held.id)
            XCTAssertEqual(from, "2025-01-09")
            XCTAssertEqual(through, "2025-01-10")
            return HistoryDownload(prices: [from: 92, through: 93], source: "模拟重试")
        })
        XCTAssertEqual(retry.total, 1)
        XCTAssertEqual(retry.failures, 0)
        let reopened = try LocalDatabase(url: url)
        let saved = try reopened.ledger().quotes
        XCTAssertEqual(saved.first { $0.id == held.id }?.history, ["2025-01-09": 92, "2025-01-10": 93])
        XCTAssertEqual(saved.first { $0.id == held.id }?.historyStatus, "ok")
        XCTAssertNil(saved.first { $0.id == custom.id })
        XCTAssertEqual(try reopened.manualPrices(for: custom).map(\.price), [Decimal(string: "8.5")!])
    }
}

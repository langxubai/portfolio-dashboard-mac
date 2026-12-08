import XCTest
@testable import FinanceCore

final class MutationTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_775_000_000)

    private func ledger() -> LedgerData {
        LedgerData(accounts: [.init(id: "a", name: "Main", currency: "CNY"),
                              .init(id: "b", name: "Main", currency: "HKD")],
                   assets: [.init(id: "x", symbol: "X", name: "测试", assetType: "Stock", currency: "USD")],
                   trades: [], manual: [], quotes: [], rates: [])
    }

    private func order(_ id: String, _ kind: String, _ amount: Decimal, _ seconds: Double,
                       price: Decimal = 3, account: String = "a", asset: String = "x") -> LedgerChange {
        .record(.init(id: id, accountID: account, assetID: asset, tradeType: kind,
                      tradeTime: now.addingTimeInterval(seconds), quantity: amount, price: price))
    }

    func testAccountLifecycleAndStaleEdits() throws {
        var data = ledger()
        let account = LedgerAccount(id: "c", name: "Trading", currency: "USD")
        var edited = account
        edited.name = "长线"
        edited.currency = "CNY"
        try data.apply(.createAccount(account), at: now)
        XCTAssertThrowsError(try data.apply(.createAccount(account), at: now))
        try data.apply(.updateAccount(before: account, after: edited), at: now)
        XCTAssertThrowsError(try data.apply(.updateAccount(before: account, after: edited), at: now))
        XCTAssertThrowsError(try data.apply(.deleteAccount(account), at: now))
        XCTAssertTrue(data.snapshot(at: now).accounts.contains(edited))
        try data.apply(.deleteAccount(edited), at: now)
        XCTAssertEqual(data.accounts.map(\.id), ["a", "b"])
    }

    func testAccountNameAndCurrencyValidation() {
        var data = ledger()
        for (name, currency) in [("  ", "CNY"), ("x\nx", "CNY"), ("MAIN", "CNY"),
                                 (String(repeating: "长", count: 256), "USD"), ("测试", "us"), ("测试", "US1")] {
            XCTAssertThrowsError(try data.apply(.createAccount(.init(id: "c", name: name, currency: currency)), at: now))
        }
        XCTAssertEqual(data.accounts.count, 2)
    }

    func testTradeReplayAndClosedAccountProtection() throws {
        var data = ledger()
        XCTAssertEqual(data.snapshot(at: now).assets.map(\.id), ["x"])
        try data.apply(order("1", "BUY", 10, -60), at: now)
        try data.apply(order("2", "DIVIDEND", 10, -30), at: now)
        let before = try XCTUnwrap(data.snapshot(at: now).accounts.first { $0.id == "a" })
        var after = before
        after.name = "新名称"
        after.currency = "EUR"
        try data.apply(.updateAccount(before: before, after: after), at: now)
        let snapshot = data.snapshot(at: now)
        XCTAssertEqual(snapshot.records.map(\.account), ["新名称", "新名称"])
        XCTAssertEqual(snapshot.holdings.first?.accountID, "a")
        XCTAssertEqual(snapshot.holdings.first?.currency, "USD")
        XCTAssertEqual(snapshot.holdings.first?.quantity, 10)
        XCTAssertThrowsError(try data.apply(order("3", "SELL", 1, -10, account: "b"), at: now))
        try data.apply(order("3", "SELL", 10, -10), at: now)
        let closed = data.snapshot(at: now)
        XCTAssertTrue(closed.holdings.isEmpty)
        XCTAssertEqual(closed.records.map(\.id), ["3", "2", "1"])
        let account = try XCTUnwrap(closed.accounts.first { $0.id == "a" })
        XCTAssertEqual(account.transactionCount, 3)
        XCTAssertThrowsError(try data.apply(.deleteAccount(account), at: now))
        XCTAssertEqual(data.trades.count, 3)
    }

    func testBackdatedSaleReservesLaterSharesAndSameTimeOrder() throws {
        var data = ledger()
        try data.apply(order("1", "BUY", 10, -90), at: now)
        try data.apply(order("2", "SELL", 8, -30), at: now)
        try data.apply(order("3", "BUY", 50, -10), at: now)
        XCTAssertThrowsError(try data.apply(order("4", "SELL", 1, -91), at: now))
        XCTAssertThrowsError(try data.apply(order("4", "SELL", 3, -60), at: now))
        try data.apply(order("4", "SELL", 2, -90), at: now)
        XCTAssertEqual(data.trades.map(\.id), ["1", "4", "2", "3"])
        XCTAssertEqual(data.snapshot(at: now).holdings.first?.quantity, 50)
    }

    func testFutureAndUnlinkedTransactionsStillProtectAccounts() throws {
        var data = ledger()
        try data.apply(order("1", "BUY", 10, -60), at: now)
        data.trades.append(.init(id: "2", accountId: "a", assetId: "x", tradeType: "SELL",
                                tradeTime: now.addingTimeInterval(60), price: 5, quantity: 7))
        data.trades.append(.init(id: "3", accountId: "b", assetId: nil, tradeType: "BUY",
                                tradeTime: now.addingTimeInterval(60), price: 5, quantity: 7))
        let snapshot = data.snapshot(at: now)
        XCTAssertEqual(snapshot.records.map(\.id), ["1"])
        XCTAssertEqual(snapshot.holdings.first?.quantity, 10)
        XCTAssertEqual(snapshot.availableToSell(accountID: "a", assetID: "x", at: now), 3)
        XCTAssertThrowsError(try data.apply(order("4", "SELL", 4, 0), at: now))
        for account in snapshot.accounts {
            XCTAssertThrowsError(try data.apply(.deleteAccount(account), at: now))
        }
    }

    func testNumericBoundariesDuplicateAndInvalidTrades() throws {
        var data = ledger()
        let good = order("1", "BUY", Decimal(string: "0.0001")!, 0, price: Decimal(string: "99999999999999.9999")!)
        try data.apply(good, at: now)
        for invalid in [good, order("2", "BUY", 1, 1), order("2", "OTHER", 1, 0), order("2", "BUY", -1, 0),
                        order("2", "BUY", 1, 0, price: -1), order("2", "BUY", 1, 0, price: 100_000_000_000_000),
                        order("2", "BUY", 1, 0, price: Decimal(string: "0.00001")!),
                        order("2", "BUY", 1, 0, account: "missing"), order("2", "BUY", 1, 0, asset: "missing")] {
            XCTAssertThrowsError(try data.apply(invalid, at: now))
        }
        XCTAssertEqual(data.trades.count, 1)
    }

    func testDemoChangesAreIsolatedAndSnapshotRoundTrips() throws {
        var demo = PortfolioLoader.demoLedger()
        let account = LedgerAccount(id: "demo-new", name: "体验账户", currency: "CNY")
        try demo.apply(.createAccount(account), at: Date())
        let result = try JSONDecoder().decode(PortfolioSnapshot.self, from: JSONEncoder().encode(demo.snapshot(at: Date())))
        XCTAssertTrue(result.accounts.contains(account))
        XCTAssertEqual(result.assets.count, 6)
        XCTAssertFalse(PortfolioLoader.demo().accounts.contains(account))
    }
}

import XCTest
@testable import FinanceCore

final class PrivacyTests: XCTestCase {
    func testSummaryRedactsLocalFieldsAndCombinesAccounts() throws {
        func row(_ id: String, _ type: String, _ symbol: String, _ price: Decimal?) -> Holding {
            Holding(id: "secret-" + id, assetID: "private-" + id, account: "never send this",
                    symbol: symbol, name: "private name", assetType: type, currency: "USD", quantity: 7,
                    averageCost: 12345, price: price, fxToCNY: 7, quoteDate: .now, source: "private", stale: false)
        }
        let holdings = [row("1", "Stock", "AAA", 20), row("2", "Stock", "AAA", 40),
                        row("3", "Custom", "MYFAMILY", 40), row("4", "ETF", "NONE", nil)]
        let snapshot = PortfolioSnapshot(asOf: .now, holdings: holdings, records: [], performance: [], warnings: ["confidential"],
                                         warningDetails: [.init(kind: .oversold, assetID: "private-1",
                                                                accountID: "secret", detail: "never send this")])
        let summary = ChatAllocation(snapshot, demo: false)
        XCTAssertEqual(summary.missingRows, 1)
        XCTAssertEqual(summary.topThreePct, 100)
        XCTAssertEqual(summary.holdings.first?.weightPct, 60)
        XCTAssertNil(summary.holdings.last?.weightPct)
        let text = String(decoding: try JSONEncoder().encode(summary), as: UTF8.self)
        for forbidden in ["MYFAMILY", "secret", "never send", "private", "12345", "confidential", "quantity", "account"] {
            XCTAssertFalse(text.contains(forbidden))
        }
    }

    func testHistoryKeepsOnlyWholeTurnsAndCurrentQuestion() throws {
        let messages = (0...20).map { i in
            ChatMessage(role: i.isMultiple(of: 2) ? "user" : "assistant",
                        content: String(repeating: "测", count: 4_000))
        }
        let truncated = ChatMessage.context(messages)
        XCTAssertEqual(truncated.count, 9)
        XCTAssertEqual(truncated.first?.role, "user")
        XCTAssertEqual(truncated.last?.id, messages.last?.id)
        let data = try JSONEncoder().encode(truncated)
        XCTAssertFalse(String(decoding: data, as: UTF8.self).contains("\"id\""))
    }

    func testReadOnlyConfigSelectsNamedFields() throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: file) }
        try "SELECTED=\"A=B\"\nUNRELATED='other'\nEMPTY=\n".write(to: file, atomically: true, encoding: .utf8)
        XCTAssertEqual(try LocalSettings.values(at: file, selecting: ["SELECTED","EMPTY"]), ["SELECTED":"A=B"])
    }
}

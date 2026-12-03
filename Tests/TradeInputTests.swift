import XCTest
@testable import FinanceCore

final class TradeInputTests: XCTestCase {
    func testEntryUsesOnlyTheTwoSelectedFields() throws {
        let direct = try TradeInput(basis: .priceQuantity, price: "3.1415", quantity: "0.0001", amount: "99")
        XCTAssertEqual(direct.amount, Decimal(string: "0.00031415"))
        XCTAssertNil(direct.enteredAmount)
        let price = try TradeInput(basis: .quantityAmount, price: "", quantity: "3", amount: "10")
        XCTAssertEqual(price.price, Decimal(string: "3.3333"))
        XCTAssertEqual(price.amount, Decimal(string: "9.9999"))
        XCTAssertEqual(price.enteredAmount, 10)
        let quantity = try TradeInput(basis: .priceAmount, price: "32", quantity: "", amount: "1")
        XCTAssertEqual(quantity.quantity, Decimal(string: "0.0313"))
        XCTAssertEqual(quantity.amount, Decimal(string: "1.0016"))
    }

    func testMalformedAndUnrepresentableInputsFail() {
        for text in ["3.14元", "1,000", "0", "-1", "1.23456", "100000000000000", "1.1.1", "3e2", ""] {
            XCTAssertThrowsError(try TradeInput(basis: .priceQuantity, price: text, quantity: "1", amount: ""))
        }
        XCTAssertThrowsError(try TradeInput(basis: .priceAmount, price: "40000", quantity: "", amount: "1"))
        XCTAssertThrowsError(try TradeInput(basis: .quantityAmount, price: "", quantity: "0.0001", amount: "10000000000"))
    }

    func testClockFormatsAndMarketDay() throws {
        let zone = try XCTUnwrap(TimeZone(identifier: "Asia/Shanghai"))
        let day = try XCTUnwrap(ISO8601DateFormatter().date(from: "2026-12-03T20:00:00Z"))
        for (text, expected) in [("1514", "15:14:00"), ("15:14", "15:14:00"), ("151430", "15:14:30"),
                                 ("15:14:30", "15:14:30"), ("0000", "00:00:00")] {
            let stamp = try TradeInput.instant(day: day, time: text, zone: zone)
            XCTAssertEqual(TradeInput.timeText(stamp, zone: zone), expected)
            XCTAssertEqual(Calendar(identifier: .gregorian).dateComponents(in: zone, from: stamp).day, 4)
        }
        for text in ["2445", "1260", "09:30:60", "12::45", "1:234", "0230:", "noon", "930"] {
            XCTAssertThrowsError(try TradeInput.instant(day: day, time: text, zone: zone))
        }
    }

    func testMissingAndRepeatedNewYorkTimesNeedCorrection() throws {
        let zone = try XCTUnwrap(TimeZone(identifier: "America/New_York"))
        let spring = try XCTUnwrap(ISO8601DateFormatter().date(from: "2026-03-08T15:00:00Z"))
        let fall = try XCTUnwrap(ISO8601DateFormatter().date(from: "2026-11-01T15:00:00Z"))
        XCTAssertThrowsError(try TradeInput.instant(day: spring, time: "0230", zone: zone))
        XCTAssertThrowsError(try TradeInput.instant(day: fall, time: "0130", zone: zone))
        let regular = try TradeInput.instant(day: spring, time: "0930", zone: zone)
        XCTAssertEqual(TradeInput.timeText(regular, zone: .gmt), "13:30:00")
    }
}

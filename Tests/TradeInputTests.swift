import XCTest
@testable import FinanceCore

final class TradeInputTests: XCTestCase {
    func testEditingPreservesFractionalSecondsAndRepeatedWallTimeUntilChanged() throws {
        let old = try XCTUnwrap(LedgerDates.parse("2025-11-02T06:15:30.123456Z"))
        let ny = try XCTUnwrap(TimeZone(identifier: "America/New_York"))
        for zone in [ny, .gmt] {
            let label = TradeInput.timeText(old, zone: zone)
            XCTAssertEqual(try TradeInput.instant(day: old, time: label, zone: zone, preserving: old), old)
        }
        XCTAssertThrowsError(try TradeInput.instant(day: old, time: "01:15:31", zone: ny, preserving: old))
        XCTAssertEqual(try TradeInput.instant(day: old, time: "06:15:31", zone: .gmt, preserving: old),
                       LedgerDates.parse("2025-11-02T06:15:31Z"))
    }

    func testShareDividendOnlyTakesPositiveUnits() throws {
        let bonus = try TradeInput(dividendShares: " 0.00000001 ")
        XCTAssertEqual(bonus.quantity, Decimal(string: "0.00000001"))
        XCTAssertEqual(bonus.price, 0)
        XCTAssertNil(bonus.enteredAmount)
        for input in ["", "-1", "0", "1.000000009", "1e-4", "100000000000000"] {
            XCTAssertThrowsError(try TradeInput(dividendShares: input))
        }
    }

    func testGiftOnlyUsesPositiveQuantityAndIgnoresHiddenPrice() throws {
        let gift = try TradeInput(basis: .priceQuantity, price: "15", quantity: "0.00000001", amount: "27", kind: .gift)
        XCTAssertEqual(gift.quantity, Decimal(string: "0.00000001"))
        XCTAssertEqual(gift.price, 0)
        XCTAssertEqual(gift.amount, 0)
        XCTAssertNil(gift.enteredAmount)
        for units in ["", "0", "-1", "0.123456789", "100000000000000"] {
            XCTAssertThrowsError(try TradeInput(basis: .priceQuantity, price: "", quantity: units, amount: "", kind: .gift))
        }
        XCTAssertThrowsError(try TradeInput(basis: .priceQuantity, price: "", quantity: "1", amount: "",
                                            precision: .shared, kind: .gift))
    }

    func testOnlyExplicitLocalBuyCanEnterZeroPrice() throws {
        let buy = try TradeInput(basis: .priceQuantity, price: " 0.0000 ", quantity: "2.12345678", amount: "1", kind: .buy)
        XCTAssertEqual(buy.price, 0)
        XCTAssertEqual(buy.quantity, Decimal(string: "2.12345678"))
        XCTAssertEqual(buy.amount, 0)
        for text in ["", ".", "-1", "0.00000", "1e-50"] {
            XCTAssertThrowsError(try TradeInput(basis: .priceQuantity, price: text, quantity: "1", amount: "", kind: .buy))
        }
        for kind in [TradeKind.sell, .dividend, .reinvest] {
            XCTAssertThrowsError(try TradeInput(basis: .priceQuantity, price: "0", quantity: "1", amount: "", kind: kind))
        }
        XCTAssertThrowsError(try TradeInput(basis: .priceQuantity, price: "0", quantity: "0", amount: "", kind: .buy))
        XCTAssertThrowsError(try TradeInput(basis: .priceQuantity, price: "0", quantity: "1", amount: "",
                                            precision: .shared, kind: .buy))
        XCTAssertThrowsError(try TradeInput(basis: .priceAmount, price: "0", quantity: "", amount: "1", kind: .buy))
        XCTAssertThrowsError(try TradeInput(basis: .quantityAmount, price: "", quantity: "1", amount: "0", kind: .buy))
        // A paid transaction whose derived price rounds to zero must still fail.
        XCTAssertThrowsError(try TradeInput(basis: .quantityAmount, price: "", quantity: "100000", amount: "1", kind: .buy))
    }

    func testEntryUsesOnlyTheTwoSelectedFields() throws {
        let direct = try TradeInput(basis: .priceQuantity, price: "3.1415", quantity: "0.0001", amount: "99")
        XCTAssertEqual(direct.amount, Decimal(string: "0.00031415"))
        XCTAssertNil(direct.enteredAmount)
        let price = try TradeInput(basis: .quantityAmount, price: "", quantity: "3", amount: "10")
        XCTAssertEqual(price.price, Decimal(string: "3.3333"))
        XCTAssertEqual(price.amount, Decimal(string: "9.9999"))
        XCTAssertEqual(price.enteredAmount, 10)
        let quantity = try TradeInput(basis: .priceAmount, price: "32", quantity: "", amount: "1")
        XCTAssertEqual(quantity.quantity, Decimal(string: "0.03125"))
        XCTAssertEqual(quantity.amount, 1)
        let shared = try TradeInput(basis: .priceAmount, price: "32", quantity: "", amount: "1", precision: .shared)
        XCTAssertEqual(shared.quantity, Decimal(string: "0.0313"))
        XCTAssertEqual(shared.amount, Decimal(string: "1.0016"))
    }

    func testMalformedAndUnrepresentableInputsFail() {
        for text in ["3.14元", "1,000", "0", "-1", "1.23456", "100000000000000", "1.1.1", "3e2", ""] {
            XCTAssertThrowsError(try TradeInput(basis: .priceQuantity, price: text, quantity: "1", amount: ""))
        }
        XCTAssertThrowsError(try TradeInput(basis: .priceAmount, price: "40000", quantity: "", amount: "1", precision: .shared))
        XCTAssertThrowsError(try TradeInput(basis: .priceAmount, price: "400000000", quantity: "", amount: "1"))
        XCTAssertThrowsError(try TradeInput(basis: .quantityAmount, price: "", quantity: "0.0001", amount: "10000000000"))
    }

    func testEightDigitSharesAndExactProductInAllEntryModes() throws {
        let units = "0.12345678", total = "0.012345678", price = "0.1"
        for basis in TradeInput.Basis.allCases {
            let input = try TradeInput(basis: basis, price: price, quantity: units, amount: total)
            XCTAssertEqual(input.quantity, Decimal(string: units))
            XCTAssertEqual(input.price, Decimal(string: price))
            XCTAssertEqual(input.amount, Decimal(string: total))
        }
        let third = try TradeInput(basis: .priceAmount, price: "3", quantity: "", amount: "1")
        XCTAssertEqual(third.quantity, Decimal(string: "0.33333333"))
        let tiny = try TradeInput(basis: .quantityAmount, price: "", quantity: "0.00000001", amount: "0.000000000001")
        XCTAssertEqual(tiny.price, Decimal(string: "0.0001"))
        XCTAssertThrowsError(try TradeInput(basis: .priceQuantity, price: "1", quantity: "0.123456789", amount: ""))
        XCTAssertThrowsError(try TradeInput(basis: .priceQuantity, price: "1", quantity: units, amount: "", precision: .shared))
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

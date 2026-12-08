import Foundation

enum TradePrecision {
    case local, shared

    var quantityDigits: Int { self == .local ? 8 : 4 }
    var amountDigits: Int { 4 + quantityDigits }
    var guidance: String {
        "单价最多 4 位小数，数量最多 \(quantityDigits) 位，总额最多 \(amountDigits) 位。"
    }
}

/// The ledger stores only unit price and quantity. Show their actual product after rounding.
struct TradeInput {
    enum Basis: String, CaseIterable {
        case priceQuantity = "单价和数量"
        case quantityAmount = "数量和总额"
        case priceAmount = "单价和总额"
    }

    enum InputError: LocalizedError {
        case number, precision(TradePrecision), range, time, ambiguous
        var errorDescription: String? {
            switch self {
            case .number: "请输入大于零的数字，小数点请用英文句点。"
            case .precision(let policy): policy.guidance
            case .range: "单价或数量超出可记录范围，请检查输入和单位。"
            case .time: "请输入该时区有效的时间，例如 15:14、1514 或 151430。"
            case .ambiguous: "夏令时切换让这个时刻出现两次，请换算为 UTC 后录入。"
            }
        }
    }

    let price: Decimal
    let quantity: Decimal
    let enteredAmount: Decimal?
    var amount: Decimal { price * quantity }

    private static func parse(_ text: String, precision: TradePrecision, digits: Int = 4,
                              total: Bool = false, allowZero: Bool = false) throws -> Decimal {
        let cleaned = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let parts = cleaned.split(separator: ".", omittingEmptySubsequences: false)
        guard (1...2).contains(parts.count), !parts.joined().isEmpty,
              cleaned.utf8.allSatisfy({ $0 == 46 || (48...57).contains($0) }),
              let value = Decimal(string: cleaned, locale: Locale(identifier: "en_US_POSIX")),
              value > 0 || (allowZero && value == 0) else { throw InputError.number }
        guard parts.count < 2 || parts[1].count <= (total ? precision.amountDigits : digits) else {
            throw InputError.precision(precision)
        }
        guard parts[0].count <= (total ? 28 : 14), parts.joined().count <= 38 else { throw InputError.range }
        return value
    }

    init(dividendShares text: String) throws {
        try self.init(basis: .priceQuantity, price: "", quantity: text, amount: "", kind: .shareDividend)
    }

    init(basis: Basis, price: String, quantity: String, amount: String,
         precision: TradePrecision = .local, kind: TradeKind? = nil) throws {
        if let kind, kind.localOnly && precision == .shared { throw InputError.range }
        if kind?.isQuantityOnly == true {
            self.quantity = try Self.parse(quantity, precision: precision, digits: precision.quantityDigits)
            self.price = 0
            enteredAmount = nil
            return
        }
        // Never turn a rounded price or a blank field into a free purchase.
        let allowZeroPrice = precision == .local && kind == .buy && basis == .priceQuantity
        func rounded(_ value: Decimal, digits: Int = 4) -> Decimal {
            var input = value, output: Decimal = 0
            NSDecimalRound(&output, &input, digits, .plain)
            return output
        }

        switch basis {
        case .priceQuantity:
            self.price = try Self.parse(price, precision: precision, allowZero: allowZeroPrice)
            self.quantity = try Self.parse(quantity, precision: precision, digits: precision.quantityDigits)
            enteredAmount = nil
        case .quantityAmount:
            let total = try Self.parse(amount, precision: precision, total: true)
            enteredAmount = total
            self.quantity = try Self.parse(quantity, precision: precision, digits: precision.quantityDigits)
            self.price = rounded(total / self.quantity)
        case .priceAmount:
            let total = try Self.parse(amount, precision: precision, total: true)
            enteredAmount = total
            self.price = try Self.parse(price, precision: precision)
            self.quantity = rounded(total / self.price, digits: precision.quantityDigits)
        }
        let limit: Decimal = 100_000_000_000_000
        guard self.price > 0 || (allowZeroPrice && self.price == 0),
              self.price < limit, self.quantity > 0, self.quantity < limit else {
            throw InputError.range
        }
    }

    static func timeText(_ date: Date, zone: TimeZone) -> String {
        let time = Calendar(identifier: .gregorian).dateComponents(in: zone, from: date)
        return String(format: "%02d:%02d:%02d", time.hour ?? 0, time.minute ?? 0, time.second ?? 0)
    }

    static func instant(day: Date, time: String, zone: TimeZone, preserving original: Date? = nil) throws -> Date {
        let text = time.trimmingCharacters(in: .whitespacesAndNewlines)
        let fields = text.split(separator: ":", omittingEmptySubsequences: false)
        let digits = fields.joined()
        guard [4, 6].contains(digits.count), digits.utf8.allSatisfy({ (48...57).contains($0) }),
              fields.count == 1 || fields.allSatisfy({ $0.count == 2 }),
              let h = Int(digits.prefix(2)), let m = Int(digits.dropFirst(2).prefix(2)),
              let s = Int(digits.count == 6 ? String(digits.suffix(2)) : "0"),
              h < 24, m < 60, s < 60 else { throw InputError.time }

        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = zone
        // Imported instants can have subsecond precision or fall in a repeated
        // hour. An unchanged wall clock must keep the exact original instant.
        if let original, calendar.isDate(day, inSameDayAs: original),
           timeText(original, zone: zone) == String(format: "%02d:%02d:%02d", h, m, s) {
            return original
        }
        // Calendar may otherwise normalize missing DST times or roll them into the next day.
        func match(_ policy: Calendar.RepeatedTimePolicy) -> Date? {
            calendar.date(bySettingHour: h, minute: m, second: s, of: day,
                          matchingPolicy: .strict, repeatedTimePolicy: policy)
        }
        guard let date = match(.first), calendar.isDate(date, inSameDayAs: day) else {
            throw InputError.time
        }
        guard date == match(.last) else { throw InputError.ambiguous }
        return date
    }
}

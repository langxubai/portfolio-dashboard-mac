import Foundation

/// A user-entered net asset value belongs to a Shanghai calendar date even if
/// an imported timestamp was expressed in UTC or the Mac changes time zones.
enum ManualPriceDay {
    static let calendar: Calendar = {
        var value = Calendar(identifier: .gregorian)
        value.timeZone = TimeZone(identifier: "Asia/Shanghai")!
        return value
    }()

    static func key(_ date: Date) -> String {
        let parts = calendar.dateComponents([.year, .month, .day], from: date)
        return String(format: "%04d-%02d-%02d", parts.year!, parts.month!, parts.day!)
    }

    static func timestamp(for day: Date, now: Date) throws -> Date {
        guard day.timeIntervalSince1970.isFinite, day <= now, calendar.component(.era, from: day) == 1,
              (1...9999).contains(calendar.component(.year, from: day)) else {
            throw LocalFailure("请选择今天或过去的有效日期。")
        }
        if calendar.isDate(day, inSameDayAs: now) { return now }
        // A backfilled date has no time of publication. Use local noon so it
        // retains its Shanghai date even in programs that display UTC days.
        guard let noon = calendar.date(bySettingHour: 12, minute: 0, second: 0, of: day) else {
            throw LocalFailure("无法识别此日期。")
        }
        return noon
    }
}

struct ManualPriceEntry: Identifiable, Equatable {
    let id: String
    let assetID: String
    let recordedAt: Date
    let price: Decimal
    let rawTimestamp: String
    let rawPrice: String
    var day: String { ManualPriceDay.key(recordedAt) }
}

struct ManualPriceChange {
    enum Action {
        case add(day: Date, price: String)
        case correct(ManualPriceEntry, price: String)
        case remove(ManualPriceEntry)
    }

    let asset: LedgerAsset
    let action: Action

    static func amount(_ input: String) -> Decimal? {
        let value = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard value.range(of: #"^[0-9]{1,14}(?:\.[0-9]{1,4})?$"#, options: .regularExpression) != nil,
              let price = Decimal(string: value, locale: Locale(identifier: "en_US_POSIX")),
              price.isFinite, price >= 0 else { return nil }
        return price
    }

    fileprivate static func storedPrice(_ input: String) throws -> String {
        guard let price = amount(input) else {
            throw LocalFailure("单位价格须为非负数，最多 14 位整数和 4 位小数。")
        }
        return NSDecimalNumber(decimal: price).stringValue
    }
}

extension LocalDatabase {
    func manualPrices(for asset: LedgerAsset) throws -> [ManualPriceEntry] {
        guard asset.assetType == "Custom",
              let item = try query("SELECT * FROM assets WHERE id = ?", [asset.id]).first,
              item["asset_type"] == "Custom", item["currency"] == asset.currency,
              item["symbol"] == asset.symbol, item["name"] == asset.name else {
            throw LocalFailure("只能为当前账本的自定义资产录价，请重新核对资产资料。")
        }
        return try query("SELECT * FROM custom_asset_prices WHERE asset_id = ?", [asset.id]).map { row in
            guard let id = row["id"], let rawPrice = row["price"], let rawTimestamp = row["recorded_at"],
                  let price = Decimal(string: rawPrice, locale: Locale(identifier: "en_US_POSIX")),
                  price.isFinite, let date = LedgerDates.parse(rawTimestamp) else {
                throw LocalFailure("存在无法读取的价格或时间，请检查导入文件。")
            }
            return ManualPriceEntry(id: id, assetID: asset.id, recordedAt: date, price: price,
                                    rawTimestamp: rawTimestamp, rawPrice: rawPrice)
        }.sorted { ($0.recordedAt, $0.id) > ($1.recordedAt, $1.id) }
    }

    func applyManualPrice(_ operation: ManualPriceChange, now: Date = .now) throws {
        try transaction {
            let asset = operation.asset
            let rows = try manualPrices(for: asset)
            let changed = LocalFailure("这条价格已更改或删除，请刷新价格记录后再操作。")
            switch operation.action {
            case .add(let day, let input):
                let timestamp = try ManualPriceDay.timestamp(for: day, now: now)
                let key = ManualPriceDay.key(timestamp)
                guard !rows.contains(where: { $0.day == key }) else {
                    throw LocalFailure("\(key) 已有价格，请在价格记录中选择要更正的一笔。")
                }
                let price = try ManualPriceChange.storedPrice(input)
                try execute("INSERT INTO custom_asset_prices (id,asset_id,price,recorded_at) VALUES (?,?,?,?)",
                            [UUID().uuidString.lowercased(), asset.id, price, Self.stamp(timestamp)])
            case .correct(let before, let input):
                guard rows.contains(before) else { throw changed }
                guard before.recordedAt <= now else { throw LocalFailure("无法更正未来日期的价格。") }
                let price = try ManualPriceChange.storedPrice(input)
                // Keep the original timestamp, including the offset and any
                // fractional seconds, when correcting an imported record.
                try execute("UPDATE custom_asset_prices SET price=? WHERE asset_id=? AND id=?",
                            [price, asset.id, before.id])
            case .remove(let before):
                guard rows.contains(before) else { throw changed }
                try execute("DELETE FROM custom_asset_prices WHERE asset_id=? AND id=?", [asset.id, before.id])
            }
        }
    }
}

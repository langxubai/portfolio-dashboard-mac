import Foundation

struct HistoryRangeRequest: Equatable, Codable {
    let from: String
    let through: String
}

struct HistoryRow: Identifiable {
    let asset: LedgerAsset
    var id: String { asset.id }
    let firstTrade: String?
    let start: String?
    let end: String?
    let count: Int
    let updated: Date?
    let issue: String?
    let source: String?
    let ranges: [HistoryRangeRequest]
}

enum HistoryDay {
    private static func zone(_ asset: MarketAsset) -> TimeZone {
        if asset.assetType == "Custom" { return ManualPriceDay.calendar.timeZone }
        if asset.assetType == "Crypto" { return .gmt }
        if asset.assetType != "Custom", asset.currency.uppercased() == "USD" {
            return TimeZone(identifier: "America/New_York")!
        }
        return TimeZone(identifier: asset.currency.uppercased() == "HKD" ? "Asia/Hong_Kong" : "Asia/Shanghai")!
    }

    static func key(_ date: Date, asset: MarketAsset) -> String {
        let style = Date.ISO8601FormatStyle(timeZone: zone(asset)).year().month().day()
        return date.formatted(style)
    }

    // Calendar keys are represented by UTC midnight for arithmetic only,
    // avoiding DST gaps when advancing local market dates by one day.
    static func day(_ key: String) -> Date? {
        guard key.utf8.count == 10, let value = LedgerDates.parse(key), value.formatted(LedgerDates.day) == key
        else { return nil }
        return value
    }

    static func settled(_ now: Date, asset: MarketAsset) -> String {
        let today = key(now, asset: asset)
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = zone(asset)
        let minute = calendar.component(.hour, from: now) * 60 + calendar.component(.minute, from: now)
        // Allow a publication delay. A current quote can still be displayed
        // before the market's last daily observation becomes available.
        let cut: Int
        switch asset.assetType {
        case "Crypto": cut = 24 * 60
        case "FundCN": cut = 22 * 60
        default: cut = asset.currency.uppercased() == "CNY" ? 15 * 60 + 20 : 16 * 60 + 20
        }
        guard minute < cut, let date = day(today) else { return today }
        return date.addingTimeInterval(-86400).formatted(LedgerDates.day)
    }
}

extension LedgerAsset {
    var historyInstrument: MarketAsset {
        .init(id: id, symbol: symbol, assetType: assetType, currency: currency)
    }
}

/// A disposable local index. The actual prices and their public provenance
/// stay in market_asset_snapshots and remain compatible with the seven-table export.
struct HistoryCoverage: Codable {
    var provisional = Set<String>()
    var nonTrading = Set<String>()
    var attemptedFrom: String?

    mutating func confirm(_ keys: [String], covered: [HistoryRangeRequest]) {
        provisional.subtract(keys)
        nonTrading.subtract(keys)
        // A short gap *between* returned prices can be a holiday or a halt.
        // Never mark unreturned leading/trailing pages, or long gaps, complete.
        for range in covered {
            let days = keys.filter { $0 >= range.from && $0 <= range.through }
            for (left, right) in zip(days, days.dropFirst()) {
                guard let start = HistoryDay.day(left), let end = HistoryDay.day(right),
                      end.timeIntervalSince(start) <= 12 * 86400 else { continue }
                var cursor = start.addingTimeInterval(86400)
                while cursor < end {
                    nonTrading.insert(cursor.formatted(LedgerDates.day))
                    cursor.addTimeInterval(86400)
                }
            }
        }
    }

    func requests(asset: MarketAsset, first: String, keys: [String], now: Date, force: Bool,
                  attempted: Date?) -> [HistoryRangeRequest] {
        let through = HistoryDay.settled(now, asset: asset)
        guard let initial = HistoryDay.day(first), let final = HistoryDay.day(through), initial <= final else { return [] }
        let continuous = asset.assetType == "Crypto"
        var utc = Calendar(identifier: .gregorian)
        utc.timeZone = .gmt
        func tradable(_ day: Date) -> Bool {
            continuous || (2...6).contains(utc.component(.weekday, from: day))
        }
        if !force, let attempted, let attemptedFrom, attemptedFrom <= first,
           now >= attempted, now.timeIntervalSince(attempted) < 1800,
           HistoryDay.key(attempted, asset: asset) == HistoryDay.key(now, asset: asset),
           HistoryDay.settled(attempted, asset: asset) == through {
            return []
        }
        let good = force ? Set<String>() : Set(keys).subtracting(provisional)
        let known = force || continuous ? good : good.union(nonTrading)
        var cursor = initial
        var requests = [HistoryRangeRequest]()
        // Walk gaps between sorted known days rather than allocating one entry
        // per calendar day since a potentially very old imported transaction.
        let boundaries = known.filter { $0 >= first && $0 <= through }.sorted().compactMap(HistoryDay.day)
        for boundary in boundaries + [final.addingTimeInterval(86400)] {
            let prior = cursor.addingTimeInterval(-86400)
            var start = cursor
            var end = boundary.addingTimeInterval(-86400)
            cursor = boundary.addingTimeInterval(86400)
            while start <= end, !tradable(start) { start.addTimeInterval(86400) }
            while end >= start, !tradable(end) { end.addTimeInterval(-86400) }
            guard start <= end else { continue }
            // Bracket short interior gaps so a day off can be verified in
            // one request. A provider returning no prices is never evidence.
            if !continuous, prior >= initial, boundary <= final, boundary.timeIntervalSince(prior) <= 12 * 86400 {
                if good.contains(prior.formatted(LedgerDates.day)), good.contains(boundary.formatted(LedgerDates.day)) {
                    start = prior
                    end = boundary
                }
            }
            requests.append(.init(from: start.formatted(LedgerDates.day), through: end.formatted(LedgerDates.day)))
        }
        return requests
    }
}

import Foundation

extension LocalDatabase {
    /// One consistent read across the ledger, reported dates and manual values.
    func historyRows(at now: Date, force: Bool = false) throws -> [HistoryRow] {
        let (catalogue, buys, manual, snapshots, index) = try transaction {
            let hasIndex = try !query("SELECT 1 FROM sqlite_master WHERE type='table' AND name='history_coverage'").isEmpty
            return try (rows("assets"),
                        query("SELECT asset_id,trade_time FROM transactions WHERE trade_type IN ('BUY','SHARE_DIVIDEND','REINVEST','GIFT') AND account_id IS NOT NULL"),
                        query("SELECT asset_id,recorded_at FROM custom_asset_prices WHERE CAST(price AS REAL)>=0"),
                        query("SELECT asset_id,history,history_source,history_attempted_at,history_fetched_at,history_error,history_status,quote_as_of FROM market_asset_snapshots"),
                        hasIndex ? query("SELECT asset_id,details FROM history_coverage") : [])
        }
        var earliest = [String:Date]()
        for buy in buys {
            guard let id = buy["asset_id"], let date = LedgerDates.parse(buy["trade_time"]), date <= now else { continue }
            earliest[id] = min(earliest[id] ?? date, date)
        }
        var manualDates = [String:Set<String>]()
        var manualUpdates = [String:Date]()
        for item in manual {
            guard let id = item["asset_id"], let date = LedgerDates.parse(item["recorded_at"]), date <= now else { continue }
            manualDates[id, default: []].insert(ManualPriceDay.key(date))
            manualUpdates[id] = max(manualUpdates[id] ?? date, date)
        }
        let market = Dictionary(grouping: snapshots) { $0["asset_id"] ?? "" }
        let details = Dictionary(grouping: index) { $0["asset_id"] ?? "" }
        return try catalogue.map { row -> HistoryRow in
            guard let id = row["id"], let symbol = row["symbol"], let name = row["name"],
                  let currency = row["currency"], let type = row["asset_type"] else {
                throw LocalFailure("无法读取资产，缺少必要的资产字段。")
            }
            let asset = LedgerAsset(id: id, symbol: symbol, name: name, assetType: type, currency: currency)
            let instrument = asset.historyInstrument
            let first = earliest[id].map { HistoryDay.key($0, asset: instrument) }
            if type == "Custom" {
                let dates = manualDates[id] ?? []
                return HistoryRow(asset: asset, firstTrade: first, start: dates.min(), end: dates.max(), count: dates.count,
                                  updated: manualUpdates[id], issue: nil, source: "手动录入", ranges: [])
            }
            let current = market[id]?.first
            let attempted = LedgerDates.parse(current?["history_attempted_at"])
            let fetched = LedgerDates.parse(current?["history_fetched_at"])
            let history = try Self.dailyPrices(current?["history"])
            let today = HistoryDay.key(now, asset: instrument)
            let keys = history.compactMap { $0.value > 0 && $0.key <= today ? $0.key : nil }
            let metadata = details[id]?.first?["details"]
            var coverage = Self.coverage(metadata)
            // Imported snapshots do not include the derived local index. If a
            // recent quote postdates the last verified download, check it again.
            if metadata == nil, let quote = LedgerDates.parse(current?["quote_as_of"]) {
                let day = HistoryDay.key(quote, asset: instrument)
                if fetched.map({ HistoryDay.settled($0, asset: instrument) < day }) ?? true {
                    coverage.provisional.insert(day)
                }
            }
            var ranges = [HistoryRangeRequest]()
            if let first, HistoryProvider.supports(instrument) {
                ranges = coverage.requests(asset: instrument, first: first, keys: keys, now: now, force: force, attempted: attempted)
            }
            let issue = current?["history_error"] ?? (current?["history_status"] == "error" ? "上次获取历史行情未成功。" : nil)
            return HistoryRow(asset: asset, firstTrade: first, start: keys.min(), end: keys.max(), count: keys.count,
                              updated: fetched ?? attempted, issue: issue, source: current?["history_source"], ranges: ranges)
        }.sorted { $0.asset.symbol.localizedStandardCompare($1.asset.symbol) == .orderedAscending }
    }

    /// Network work finishes before this transaction. Re-read the current
    /// snapshot under the write lock so concurrent quote refreshes survive.
    func storeHistory(asset: LedgerAsset, prices: [String:Decimal], source: String?, issue: String?,
                      at now: Date, covered: [HistoryRangeRequest]? = nil) throws {
        guard asset.assetType != "Custom" else { throw LocalFailure("自定义资产只允许手动录价。") }
        let stamp = Self.stamp(now)
        let cutoff = HistoryDay.settled(now, asset: asset.historyInstrument)
        guard prices.allSatisfy({ HistoryDay.day($0.key) != nil && $0.key <= cutoff && $0.value.isFinite && $0.value > 0 }) else {
            throw LocalFailure("历史行情含无效日期、尚未收盘的日期或无效价格。")
        }
        try transaction {
            guard let original = try query("SELECT * FROM assets WHERE id=?", [asset.id]).first,
                  original["symbol"] == asset.symbol, original["asset_type"] == asset.assetType,
                  original["currency"] == asset.currency else { throw LocalFailure("资产已变化，请重新加载历史行情。") }
            let snapshot = try query("SELECT history,history_attempted_at FROM market_asset_snapshots WHERE asset_id=?", [asset.id]).first
            if let newer = LedgerDates.parse(snapshot?["history_attempted_at"]), newer > now { return }
            var history = try Self.dailyPrices(snapshot?["history"])
            history.merge(prices) { _, value in value }
            let problem = issue ?? (prices.isEmpty ? "未收到有效日线，已保留原有历史。" : nil)
            let newSource = prices.isEmpty ? nil : source
            let raw = prices.isEmpty ? snapshot?["history"] ?? "{}" : try Self.encodeHistory(history)
            try execute("""
                INSERT INTO market_asset_snapshots
                  (asset_id,symbol,source,history,history_status,history_error,history_attempted_at,history_fetched_at,history_source,updated_at)
                VALUES (?,?,?,?,?,?,?,?,?,?)
                ON CONFLICT(asset_id) DO UPDATE SET
                  history=excluded.history,history_status=excluded.history_status,history_error=excluded.history_error,
                  history_attempted_at=excluded.history_attempted_at,
                  history_fetched_at=coalesce(excluded.history_fetched_at,history_fetched_at),
                  history_source=coalesce(excluded.history_source,history_source),updated_at=excluded.updated_at
                """, [asset.id, asset.symbol, newSource ?? "pending", raw,
                      problem == nil ? "ok" : "error", problem, stamp, prices.isEmpty ? nil : stamp, newSource, stamp])
            var index = try readCoverage(asset.id)
            let sorted = prices.keys.sorted()
            var bounds = covered ?? []
            if covered == nil, problem == nil, let first = sorted.first, let last = sorted.last {
                bounds = [.init(from: first, through: last)]
            }
            index.confirm(sorted, covered: bounds)
            let buys = try query("SELECT trade_time FROM transactions WHERE asset_id=? AND trade_type IN ('BUY','SHARE_DIVIDEND','REINVEST','GIFT') AND account_id IS NOT NULL", [asset.id])
            index.attemptedFrom = buys.compactMap { LedgerDates.parse($0["trade_time"]) }.filter { $0 <= now }.min()
                .map { HistoryDay.key($0, asset: asset.historyInstrument) }
            try saveCoverage(index, id: asset.id)
        }
    }

    /// Called inside cache()'s transaction. A quote is evidence for this day
    /// only; it cannot replace a confirmed daily close or satisfy a backfill.
    func cacheSample(asset: MarketAsset, date: Date, price: Decimal) throws {
        guard asset.assetType != "Custom" else { return }
        let day = HistoryDay.key(date, asset: asset)
        let row = try query("SELECT history FROM market_asset_snapshots WHERE asset_id=?", [asset.id]).first
        var values = try Self.dailyPrices(row?["history"])
        var state = try readCoverage(asset.id)
        guard values[day] == nil || state.provisional.contains(day) else { return }
        values[day] = price
        state.provisional.insert(day)
        state.nonTrading.remove(day)
        try execute("UPDATE market_asset_snapshots SET history=? WHERE asset_id=?", [try Self.encodeHistory(values), asset.id])
        try saveCoverage(state, id: asset.id)
    }

    private static func dailyPrices(_ raw: String?) throws -> [String:Decimal] {
        guard let raw else { return [:] }
        guard let values = try? JSONDecoder().decode([String:Decimal].self, from: Data(raw.utf8)) else {
            throw LocalFailure("本地历史价格格式异常，请先核对原有行情快照。")
        }
        return values
    }

    private static func encodeHistory<T: Encodable>(_ value: T) throws -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return String(decoding: try encoder.encode(value), as: UTF8.self)
    }

    private static func coverage(_ raw: String?) -> HistoryCoverage {
        guard let raw, let state = try? JSONDecoder().decode(HistoryCoverage.self, from: Data(raw.utf8)) else {
            return HistoryCoverage()
        }
        return state
    }

    private func readCoverage(_ id: String) throws -> HistoryCoverage {
        try execute("""
            CREATE TABLE IF NOT EXISTS history_coverage(
              asset_id TEXT PRIMARY KEY NOT NULL REFERENCES market_asset_snapshots(asset_id) ON DELETE CASCADE,
              details TEXT NOT NULL)
            """)
        return Self.coverage(try query("SELECT details FROM history_coverage WHERE asset_id=?", [id]).first?["details"])
    }

    private func saveCoverage(_ state: HistoryCoverage, id: String) throws {
        try execute("""
            INSERT INTO history_coverage(asset_id,details) VALUES (?,?)
            ON CONFLICT(asset_id) DO UPDATE SET details=excluded.details
            """, [id, try Self.encodeHistory(state)])
    }
}

import Foundation

/// Keep the database's decimal strings and timestamps intact until an actual
/// calculation is needed. SQLite's REAL representation loses decimal precision.
private extension Dictionary where Key == String, Value == String {
    func field(_ key: String) throws -> String {
        guard let value = self[key] else { throw LocalFailure("账本中缺少 \(key) 字段。") }
        return value
    }

    func decimal(_ key: String) throws -> Decimal {
        let raw = try field(key)
        guard raw.range(of: #"^[+-]?(?:[0-9]+(?:\.[0-9]*)?|\.[0-9]+)(?:[eE][+-]?[0-9]+)?$"#,
                        options: .regularExpression) != nil,
              let value = Decimal(string: raw, locale: Locale(identifier: "en_US_POSIX")),
              value.isFinite else { throw LocalFailure("账本中的 \(key) 数值无效。") }
        return value
    }

    func time(_ key: String) throws -> Date {
        guard let value = LedgerDates.parse(self[key]) else { throw LocalFailure("账本中的 \(key) 时间无效。") }
        return value
    }

    func minutes(_ key: String) throws -> Int? {
        guard let value = self[key] else { return nil }
        guard let number = Int32(value) else { throw LocalFailure("提醒的 \(key) 分钟数无效。") }
        return Int(number)
    }
}

extension LocalDatabase {
    /// The caller may already hold a transaction, for example while validating
    /// an import. Never start or commit a transaction in these projection methods.
    func ledger() throws -> LedgerData {
        try loadLedger(includePrices: true)
    }

    private func loadLedger(includePrices: Bool) throws -> LedgerData {
        let accounts = try rows("accounts").map { row in
            try LedgerData.Account(id: row.field("id"), name: row.field("name"), currency: row.field("currency"))
        }
        let assets = try rows("assets").map { row in
            try LedgerData.Asset(id: row.field("id"), symbol: row.field("symbol"), name: row.field("name"),
                                 assetType: row.field("asset_type"), currency: row.field("currency"))
        }
        // Supabase uses trade_time, created_at, id. Sort by actual instants,
        // since two imported strings may use different UTC offsets.
        let trades = try rows("transactions").map { row in
            try LedgerData.Trade(id: row.field("id"), accountId: row["account_id"],
                                 assetId: row["asset_id"], tradeType: row.field("trade_type"),
                                 tradeTime: row.time("trade_time"), price: row.decimal("price"),
                                 quantity: row.decimal("quantity"), createdAt: row.time("created_at"))
        }.sorted(by: LedgerData.Trade.precedes)
        // Account/transaction validation uses the position replay only. Avoid
        // holding the writer lock while decoding years of imported quotes.
        if !includePrices {
            return LedgerData(accounts: accounts, assets: assets, trades: trades, manual: [], quotes: [], rates: [])
        }
        let manual = try rows("custom_asset_prices").map { row in
            try LedgerData.Manual(id: row.field("id"), assetId: row["asset_id"], price: row.decimal("price"),
                                  recordedAt: row.time("recorded_at"))
        }.sorted { ($0.recordedAt, $0.id) < ($1.recordedAt, $1.id) }
        let quotes = try rows("market_asset_snapshots").map { row in
            let data = Data(try row.field("history").utf8)
            guard let prices = try? JSONDecoder().decode([String: Decimal].self, from: data),
                  prices.allSatisfy({ $0.value.isFinite && $0.key.count == 10 && LedgerDates.parse($0.key) != nil })
            else { throw LocalFailure("行情历史须为以日期为键、价格为值的 JSON 对象。") }
            return try LedgerData.Quote(assetId: row.field("asset_id"), source: row.field("source"),
                                        currentPrice: row["current_price"] == nil ? nil : row.decimal("current_price"),
                                        quoteStatus: row.field("quote_status"), quoteAsOf: row["quote_as_of"],
                                        quoteFetchedAt: row["quote_fetched_at"] == nil ? nil : row.time("quote_fetched_at"),
                                        history: prices, historyStatus: row.field("history_status"))
        }
        let rates = try rows("market_fx_snapshots").map { row in
            try LedgerData.Rate(pair: row.field("pair"), targetCurrency: row.field("target_currency"),
                                baseCurrency: row.field("base_currency"),
                                rate: row["rate"] == nil ? nil : row.decimal("rate"),
                                status: row.field("status"), asOf: row["as_of"])
        }
        return LedgerData(accounts: accounts, assets: assets, trades: trades, manual: manual, quotes: quotes, rates: rates)
    }

    func previewTradeEdit(before: LedgerEntry, after: NewTrade) throws -> [LedgerWarning] {
        let ledger = try transaction { try loadLedger(includePrices: false) }
        return try ledger.previewTradeEdit(before: before, after: after, at: .now)
    }

    func save(_ change: LedgerChange) throws {
        try transaction {
            let now = Date()
            // Revalidate using the committed ledger while the write lock is held.
            // Even a second app instance cannot slip a trade into an empty account.
            try change.validate(in: loadLedger(includePrices: false).snapshot(at: now), now: now)
            let created = Self.stamp(now)
            switch change {
            case .createAsset(let item):
                guard UUID(uuidString: item.id) != nil else { throw LedgerWriteIssue.invalidID }
                try execute("INSERT INTO assets (id,symbol,name,asset_type,currency,created_at) VALUES (?,?,?,?,?,?)",
                            [item.id, item.symbol, item.name, item.assetType, item.currency, created])
            case .createAccount(let item):
                guard UUID(uuidString: item.id) != nil else { throw LedgerWriteIssue.invalidID }
                try execute("INSERT INTO accounts (id,name,currency,created_at) VALUES (?,?,?,?)",
                            [item.id, item.name, item.currency, created])
            case .updateAccount(_, let item):
                try execute("UPDATE accounts SET name = ?, currency = ? WHERE id = ?", [item.name, item.currency, item.id])
            case .deleteAccount(let item):
                try execute("DELETE FROM accounts WHERE id = ?", [item.id])
            case .updateTrade(let before, let item):
                // Only update the confirmed row. Preserve creation order and the
                // original exact spelling of unchanged decimals and timestamps.
                try execute("""
                    UPDATE transactions SET account_id=?, asset_id=?, trade_type=?,
                        price=COALESCE(?,price), quantity=COALESCE(?,quantity), trade_time=COALESCE(?,trade_time)
                    WHERE id=? AND account_id=? AND asset_id=?
                    """, [item.accountID, item.assetID, item.tradeType,
                          item.price == before.price ? nil : NSDecimalNumber(decimal: item.price).stringValue,
                          item.quantity == before.quantity ? nil : NSDecimalNumber(decimal: item.quantity).stringValue,
                          item.tradeTime == before.date ? nil : Self.stamp(item.tradeTime),
                          before.id, before.accountID, before.assetID])
                guard try query("SELECT changes() AS n").first?["n"] == "1" else { throw LedgerIssue.changed }
            case .record(let item):
                guard UUID(uuidString: item.id) != nil else { throw LedgerWriteIssue.invalidID }
                try execute("""
                    INSERT INTO transactions (id,account_id,asset_id,trade_type,price,quantity,trade_time,created_at)
                    VALUES (?,?,?,?,?,?,?,?)
                    """, [item.id, item.accountID, item.assetID, item.tradeType,
                          NSDecimalNumber(decimal: item.price).stringValue,
                          NSDecimalNumber(decimal: item.quantity).stringValue, Self.stamp(item.tradeTime), created])
            }
        }
    }

    func delete(_ plan: LedgerDeletion) throws {
        try transaction {
            // BEGIN IMMEDIATE is held through revalidation and both deletes.
            try plan.validate(in: loadLedger(includePrices: false).snapshot(at: .now))
            for record in plan.records {
                try execute("DELETE FROM transactions WHERE id=? AND account_id=? AND asset_id=?",
                            [record.id, record.accountID, record.assetID])
                guard try query("SELECT changes() AS n").first?["n"] == "1" else { throw LedgerDeletion.changed }
            }
            if let account = plan.account {
                try execute("DELETE FROM accounts WHERE id=? AND NOT EXISTS (SELECT 1 FROM transactions WHERE account_id=?)",
                            [account.id, account.id])
                guard try query("SELECT changes() AS n").first?["n"] == "1" else { throw LedgerDeletion.changed }
            }
        }
    }

    private func marketAssets() throws -> [String: MarketAsset] {
        var result: [String: MarketAsset] = [:]
        for row in try rows("assets") {
            let id = try row.field("id")
            result[id] = try MarketAsset(id: id, symbol: row.field("symbol"),
                                         assetType: row.field("asset_type"), currency: row.field("currency"))
        }
        return result
    }

    func alertRules() throws -> [MonitorRule] {
        let assets = try marketAssets()
        return try rows("alert_rules").map { row in
            let assetID = row["asset_id"]
            let enabled = row["is_active"].flatMap(Bool.init)
            if row["is_active"] != nil && enabled == nil { throw LocalFailure("提醒启用状态无效。") }
            let item = try AlertAPI.Row(id: row.field("id"), assetId: assetID, ruleType: row.field("rule_type"),
                                        direction: row.field("direction"), targetValue: row.decimal("target_value"),
                                        timeWindowMinutes: row.minutes("time_window_minutes"),
                                        cooldownMinutes: row.minutes("cooldown_minutes"), isActive: enabled,
                                        lastTriggeredAt: row["last_triggered_at"], assets: assetID.flatMap { assets[$0] })
            return try item.rule(project: "local")
        }.sorted { $0.id.uuidString < $1.id.uuidString }
    }

    func applyAlert(_ change: AlertChange) throws {
        let rule = change.rule
        guard rule.project == "local" else { throw LocalFailure("请切回这条提醒所属的账本。") }
        let id = rule.id.uuidString.lowercased()
        try transaction {
            let rules = try alertRules()
            let existing = rules.first { $0.id == rule.id }
            if case .create = change {
                var threshold = rule.threshold, rounded = Decimal()
                NSDecimalRound(&rounded, &threshold, 4, .plain)
                guard threshold.isFinite, threshold > 0, threshold == rounded, threshold < 100_000_000_000_000,
                      rule.kind != .unsupported, !rule.kind.isWindowed || (1...1440).contains(rule.windowMinutes),
                      (0...Int(Int32.max)).contains(rule.cooldownMinutes),
                      try marketAssets()[rule.asset.id] == rule.asset
                else { throw LocalFailure("请核对本地提醒的标的、阈值、时间窗口和冷却时间。") }
                guard existing == nil else { throw LocalFailure("这条提醒已存在，请刷新后核对。") }
                let kind = rule.kind.isPercentage ? "CHANGE_PERCENT" : rule.kind.isWindowed ? "CHANGE_ABS" : "TARGET_PRICE"
                let up = [.priceAbove, .percentUp, .amountUp].contains(rule.kind)
                try execute("""
                    INSERT INTO alert_rules (id,asset_id,rule_type,direction,target_value,time_window_minutes,
                                             is_active,cooldown_minutes,created_at)
                    VALUES (?,?,?,?,?,?,?,?,?)
                    """, [id, rule.asset.id, kind, up ? "UP" : "DOWN", NSDecimalNumber(decimal: threshold).stringValue,
                          rule.kind.isWindowed ? String(rule.windowMinutes) : nil,
                          String(rule.enabled), String(rule.cooldownMinutes), Self.stamp(Date())])
                return
            }
            // Includes the original timestamp and nullable fields. A delayed
            // notification receipt cannot overwrite a pause or edited condition.
            guard existing == rule else { throw LocalFailure("本地提醒已变化，请刷新后核对。") }
            switch change {
            case .create: break
            case .remove:
                try execute("DELETE FROM alert_rules WHERE id = ? COLLATE NOCASE", [id])
            case .setEnabled(_, let enabled):
                let last = enabled && !rule.kind.isWindowed && rule.kind != .unsupported ? nil : rule.remoteLastTriggeredRaw
                try execute("UPDATE alert_rules SET is_active = ?, last_triggered_at = ? WHERE id = ? COLLATE NOCASE",
                            [String(enabled), last, id])
            case .triggered(_, let date):
                guard rule.isUsable, date.timeIntervalSince1970.isFinite, date > (rule.remoteLastTriggered ?? .distantPast)
                else { throw LocalFailure("本地提醒的状态或触发时间已变化，请重新检查。") }
                try execute("UPDATE alert_rules SET last_triggered_at = ?, is_active = ? WHERE id = ? COLLATE NOCASE",
                            [Self.stamp(date), String(rule.kind.isWindowed), id])
            }
        }
    }

    /// Transactions only change fields for which a valid observation was received.
    /// In particular, a refresh does not replace imported daily closing histories.
    func cache(quotes: [String: MarketQuote], rates: [String: Decimal], at: Date, rateAsOf: String? = nil) throws {
        guard !quotes.isEmpty || !rates.isEmpty else { return }
        try transaction {
            let fetched = Self.stamp(at)
            if !quotes.isEmpty {
                let assets = try marketAssets()
                var old: [String: MarketQuote] = [:]
                for row in try query("SELECT asset_id,current_price,quote_as_of,source FROM market_asset_snapshots") {
                    if let date = LedgerDates.parse(row["quote_as_of"]), let price = try? row.decimal("current_price") {
                        old[try row.field("asset_id")] = MarketQuote(price: price, date: date, source: row["source"] ?? "")
                    }
                }
                for (id, quote) in quotes {
                    guard let asset = assets[id], asset.assetType != "Custom",
                          quote.canReplace(price: old[id]?.price, date: old[id]?.date, source: old[id]?.source, now: at),
                          let price = Self.marketNumber(quote.price, scale: 8) else { continue }
                    try execute("""
                        INSERT INTO market_asset_snapshots
                          (asset_id,symbol,source,current_price,quote_status,quote_attempted_at,quote_fetched_at,
                           history,history_status,updated_at,quote_as_of,quote_kind)
                        VALUES (?,?,?,?,'ok',?,?,'{}','pending',?,?,?)
                        ON CONFLICT(asset_id) DO UPDATE SET
                          symbol=excluded.symbol, source=excluded.source, current_price=excluded.current_price,
                          quote_status='ok', quote_error=NULL, quote_attempted_at=excluded.quote_attempted_at,
                          quote_fetched_at=excluded.quote_fetched_at, updated_at=excluded.updated_at,
                          quote_as_of=excluded.quote_as_of, quote_kind=excluded.quote_kind, quote_fallback_reason=NULL
                        """, [id, asset.symbol, quote.source, price, fetched, fetched, fetched, Self.stamp(quote.date),
                              MarketQuotes.isNAV(quote) ? "nav" : "market"])
                    if quote.canSampleDay(for: asset),
                       let rounded = Decimal(string: price, locale: Locale(identifier: "en_US_POSIX")) {
                        try cacheSample(asset: asset, date: quote.date, price: rounded)
                    }
                }
            }
            if !rates.isEmpty {
                let asOf = rateAsOf ?? fetched
                guard let date = LedgerDates.parse(asOf), date <= at else { return }
                let previous = try rows("market_fx_snapshots")
                for (code, value) in rates {
                    guard code != "CNY", code.range(of: #"^[A-Z]{3}$"#, options: .regularExpression) != nil,
                          let rate = Self.marketNumber(value, scale: 10) else { continue }
                    let row = previous.first { $0["target_currency"] == code && $0["base_currency"] == "CNY" }
                    guard date >= (LedgerDates.parse(row?["as_of"]) ?? .distantPast) else { continue }
                    let pair = row?["pair"] ?? code + "/CNY"
                    try execute("""
                        INSERT INTO market_fx_snapshots
                          (pair,target_currency,base_currency,rate,source,status,attempted_at,fetched_at,updated_at,as_of,kind)
                        VALUES (?,?,'CNY',?,'frankfurter','ok',?,?,?,?,'reference')
                        ON CONFLICT(pair) DO UPDATE SET
                          rate=excluded.rate,source=excluded.source,status='ok',error=NULL,attempted_at=excluded.attempted_at,
                          fetched_at=excluded.fetched_at,updated_at=excluded.updated_at,as_of=excluded.as_of,kind=excluded.kind
                        WHERE target_currency=excluded.target_currency AND base_currency=excluded.base_currency
                        """, [pair, code, rate, fetched, fetched, fetched, asOf])
                }
            }
        }
    }

    private static func marketNumber(_ value: Decimal, scale: Int) -> String? {
        guard value.isFinite, value > 0 else { return nil }
        var number = value, rounded = Decimal()
        NSDecimalRound(&rounded, &number, scale, .plain)
        guard rounded > 0, rounded < Decimal(sign: .plus, exponent: 24 - scale, significand: 1) else { return nil }
        return NSDecimalNumber(decimal: rounded).stringValue
    }
}

import Foundation

struct InvalidChange: LocalizedError {
    let errorDescription: String?
    init(_ explanation: String) { errorDescription = explanation }
}

struct SaleAvailability {
    let balance: Decimal
    let limit: Decimal
    let precision: SharePrecision

    func closesWithRemainder(_ quantity: Decimal) -> Bool {
        quantity > 0 && quantity != balance && limit == balance &&
            precision.normalized(balance - quantity, beforeSale: balance) == 0
    }
}

extension PortfolioSnapshot {
    func availableToSell(accountID: String, assetID: String, at time: Date) -> Decimal {
        saleAvailability(accountID: accountID, assetID: assetID, at: time).limit
    }

    func saleAvailability(accountID: String, assetID: String, at time: Date) -> SaleAvailability {
        let precision = SharePrecision(assetType: assets.first { $0.id == assetID }?.assetType)
        func positionKind(_ entry: LedgerEntry) -> TradeKind? {
            guard entry.accountID == accountID, entry.assetID == assetID,
                  let kind = TradeKind(rawValue: entry.tradeType),
                  kind.validPositionEntry(price: entry.price, quantity: entry.quantity) else { return nil }
            return kind
        }
        var balance: Decimal = 0
        // Existing same-time entries precede this order. Records are stored newest first.
        for entry in records.reversed() where entry.date <= time {
            guard let kind = positionKind(entry) else { continue }
            if kind.addsShares { balance += entry.quantity }
            else { balance = max(0, precision.normalized(balance - entry.quantity, beforeSale: balance)) }
        }
        // Work backwards to reserve shares for every subsequent sale. A small but
        // necessary reserve must survive normalization after each earlier sale.
        var required: Decimal = 0
        func reserve(_ entry: LedgerEntry) {
            guard let kind = positionKind(entry) else { return }
            if kind.addsShares {
                required = max(0, required - entry.quantity)
            } else {
                // The later sale may have more shares than its bare minimum.
                // Even two tiny sales need a nonzero reserve after the first.
                required = precision.requiredReserve(required) + entry.quantity
            }
        }
        scheduledRecords.reversed().forEach(reserve)
        records.prefix { $0.date > time }.forEach(reserve)
        let minimum = balance < SharePrecision.threshold ? required : precision.requiredReserve(required)
        return SaleAvailability(balance: balance, limit: max(0, balance - minimum), precision: precision)
    }
}

extension LedgerAsset {
    func validateCreation(existing: [LedgerAsset]) throws {
        guard !id.isEmpty, !existing.contains(where: { $0.id.caseInsensitiveCompare(id) == .orderedSame }) else {
            throw InvalidChange("资产编号已存在或无效，请刷新资产目录后核对。")
        }
        guard Self.supportedTypes.contains(assetType) else { throw InvalidChange("请选择有效的资产类型。") }
        guard !name.isEmpty, name.unicodeScalars.count <= 255,
              name == name.trimmingCharacters(in: .whitespacesAndNewlines),
              name.rangeOfCharacter(from: .controlCharacters) == nil else {
            throw InvalidChange("资产名称须为 1 至 255 个字符，首尾不能有空格，也不能包含换行。")
        }
        guard !symbol.isEmpty, symbol.unicodeScalars.count <= 50,
              symbol.rangeOfCharacter(from: .controlCharacters) == nil,
              symbol == Self.canonicalSymbol(symbol) else {
            throw InvalidChange("资产代码须为 1 至 50 个字符，请核对大小写、空格和市场后缀。")
        }
        guard currency.utf8.count == 3, currency.utf8.allSatisfy({ (65...90).contains($0) }) else {
            throw InvalidChange("币种请用三位大写字母，例如 CNY、USD。")
        }
        if assetType == "FundCN" {
            guard symbol.utf8.count == 6, symbol.utf8.allSatisfy({ (48...57).contains($0) }) else {
                throw InvalidChange("中国场外基金请使用 6 位数字代码，保留开头的零。")
            }
        }
        guard !existing.contains(where: { Self.canonicalSymbol($0.symbol) == symbol }) else {
            throw InvalidChange("资产代码已存在，请从资产目录中选择，多个账户可共用同一资产。")
        }
    }
}

extension LedgerChange {
    func validate(in snapshot: PortfolioSnapshot, now: Date = Date(), precision: TradePrecision = .local) throws {
        func checkDetails(_ account: LedgerAccount) throws {
            let name = account.name.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !name.isEmpty, name == account.name, name.unicodeScalars.count <= 255,
                  name.rangeOfCharacter(from: .controlCharacters) == nil else {
                throw InvalidChange("账户名须为 1 至 255 个字符，首尾不能有空格，也不能包含换行。")
            }
            guard account.currency.utf8.count == 3,
                  account.currency.utf8.allSatisfy({ (65...90).contains($0) }) else {
                throw InvalidChange("币种请用三位大写字母，例如 CNY、USD。")
            }
            if snapshot.accounts.contains(where: {
                $0.id != account.id && $0.currency.uppercased() == account.currency &&
                    $0.name.trimmingCharacters(in: .whitespacesAndNewlines).caseInsensitiveCompare(name) == .orderedSame
            }) {
                throw InvalidChange("已存在同名、同币种的账户，请换一个名称。")
            }
        }

        func checkTradeFields(_ trade: NewTrade) throws {
            guard snapshot.accounts.contains(where: { $0.id == trade.accountID }),
                  snapshot.assets.contains(where: { $0.id == trade.assetID }) else {
                throw InvalidChange("请选择有效的账户和资产。若刚刚修改过账本，请重新同步。")
            }
            guard let kind = TradeKind(rawValue: trade.tradeType) else {
                throw InvalidChange("请选择有效的交易类型。")
            }
            if kind.localOnly && precision == .shared {
                throw InvalidChange("共享账本暂不支持免费获赠、份额分红或红利再投，请使用本地账本。")
            }
            if kind.isQuantityOnly && trade.price != 0 {
                throw InvalidChange("免费获赠和份额分红仅记录到账数量。如有再投成交价，请选择红利再投。")
            }
            guard trade.tradeTime <= now, trade.tradeTime.timeIntervalSinceReferenceDate.isFinite else {
                throw InvalidChange("交易时间不能晚于当前时间。")
            }
            var fields = [(trade.quantity, precision.quantityDigits)]
            let zeroBuy = kind == .buy && trade.price == 0 && precision == .local
            if !kind.isQuantityOnly && !zeroBuy { fields.append((trade.price, 4)) }
            for (number, digits) in fields {
                var value = number
                var rounded = Decimal()
                NSDecimalRound(&rounded, &value, digits, .plain)
                guard !value.isNaN, value > 0, value < 100_000_000_000_000, rounded == value else {
                    if kind.isQuantityOnly || zeroBuy { throw InvalidChange("到账份额须为正，最多 14 位整数、8 位小数。") }
                    throw InvalidChange("单价和数量须为正，整数最多 14 位。" + precision.guidance)
                }
            }
        }

        switch self {
        case .createAsset(let asset):
            try asset.validateCreation(existing: snapshot.assets)
        case .createAccount(let account):
            guard !account.id.isEmpty, account.transactionCount == 0,
                  !snapshot.accounts.contains(where: { $0.id.caseInsensitiveCompare(account.id) == .orderedSame }) else {
                throw InvalidChange("账户编号已存在或无效，请同步后核对。")
            }
            try checkDetails(account)
        case .updateAccount(let before, let after):
            guard before.id == after.id, snapshot.accounts.contains(before) else {
                throw InvalidChange("账户已经发生变化，请重新同步后编辑。")
            }
            try checkDetails(after)
        case .deleteAccount(let account):
            guard let current = snapshot.accounts.first(where: { $0.id == account.id }) else {
                throw InvalidChange("未找到账户，请重新同步。")
            }
            guard current.transactionCount == 0 else {
                throw InvalidChange("此账户已有交易记录，即使已清仓也不能删除。")
            }
            guard current == account else { throw InvalidChange("账户已发生变化，请重新同步后确认。") }
        case .updateTrade(let before, let trade):
            guard precision == .local else { throw InvalidChange("仅本地和示例账本支持编辑交易。") }
            guard !before.id.isEmpty, before.id == trade.id, snapshot.records.contains(before) else {
                throw InvalidChange("这笔交易已被修改或删除，请刷新后重新编辑。")
            }
            try checkTradeFields(trade)
            guard before.accountID != trade.accountID || before.assetID != trade.assetID ||
                    before.tradeType != trade.tradeType || before.date != trade.tradeTime ||
                    before.quantity != trade.quantity || before.price != trade.price else {
                throw InvalidChange("交易内容没有变化。")
            }
            // Historical corrections may temporarily leave another row oversold.
            // Preview the affected positions and continue to warn after saving.
        case .record(let trade):
            guard !trade.id.isEmpty,
                  !snapshot.records.contains(where: { $0.id.caseInsensitiveCompare(trade.id) == .orderedSame }),
                  !snapshot.scheduledRecords.contains(where: { $0.id.caseInsensitiveCompare(trade.id) == .orderedSame }) else {
                throw InvalidChange("交易编号已存在或无效，请先同步并核对流水。")
            }
            try checkTradeFields(trade)
            if trade.tradeType == "SELL" {
                let sale = snapshot.saleAvailability(accountID: trade.accountID, assetID: trade.assetID,
                                                     at: trade.tradeTime)
                guard trade.quantity <= sale.limit || sale.closesWithRemainder(trade.quantity) else {
                    throw InvalidChange("按交易时间和后续流水计算，最多可卖 \(sale.limit) 份。请核对账户、买卖方向、数量和时间。")
                }
            }
        }
    }
}

extension LedgerData {
    /// Replay a copy in the same order as a committed edit. Changing account or
    /// asset can leave a shortfall in the old position as well as the new one.
    func previewTradeEdit(before: LedgerEntry, after: NewTrade, at now: Date) throws -> [LedgerWarning] {
        var copy = self
        try copy.apply(.updateTrade(before: before, after: after), at: now)
        return (copy.snapshot(at: now).warningDetails ?? []).filter { issue in
            issue.kind == .oversold && (
                (issue.accountID == before.accountID && issue.assetID == before.assetID) ||
                (issue.accountID == after.accountID && issue.assetID == after.assetID)
            )
        }
    }

    /// Demo edits use the same validation and replay as the connected ledger.
    mutating func apply(_ change: LedgerChange, at now: Date) throws {
        try change.validate(in: snapshot(at: now), now: now)
        switch change {
        case .createAsset(let asset):
            assets.append(.init(id: asset.id, symbol: asset.symbol, name: asset.name,
                                assetType: asset.assetType, currency: asset.currency))
        case .createAccount(let account):
            accounts.append(.init(id: account.id, name: account.name, currency: account.currency))
        case .updateAccount(let before, let after):
            guard let i = accounts.firstIndex(where: { $0.id == before.id }) else { throw LedgerIssue.changed }
            accounts[i] = .init(id: before.id, name: after.name, currency: after.currency)
        case .deleteAccount(let account):
            accounts.removeAll { $0.id == account.id }
        case .updateTrade(let before, let trade):
            guard let i = trades.firstIndex(where: { $0.id == before.id }) else { throw LedgerIssue.changed }
            trades[i] = Trade(id: before.id, accountId: trade.accountID, assetId: trade.assetID,
                              tradeType: trade.tradeType, tradeTime: trade.tradeTime,
                              price: trade.price, quantity: trade.quantity, createdAt: trades[i].createdAt)
            if before.date != trade.tradeTime { trades.sort(by: Trade.precedes) }
        case .record(let trade):
            let row = Trade(id: trade.id, accountId: trade.accountID, assetId: trade.assetID,
                            tradeType: trade.tradeType, tradeTime: trade.tradeTime,
                            price: trade.price, quantity: trade.quantity)
            let index = trades.firstIndex(where: { $0.tradeTime > row.tradeTime }) ?? trades.endIndex
            trades.insert(row, at: index)
        }
    }
}

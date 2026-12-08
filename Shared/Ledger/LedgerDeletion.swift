import Foundation

/// A preview always identifies the exact ordered rows the user will remove.
/// Never turn a transaction selection into an implicit account-wide delete.
struct LedgerDeletion: Identifiable {
    let id = UUID()
    let account: LedgerAccount?
    let records: [LedgerEntry]
    let usedShareTolerance: Bool

    static var changed: InvalidChange {
        InvalidChange("账户或交易记录已变化，请刷新账本后重新选择并确认。")
    }

    func validate(in current: PortfolioSnapshot) throws {
        let fresh: LedgerDeletion
        if let account {
            fresh = try current.deletion(accountID: account.id)
        } else {
            fresh = try current.deletion(recordIDs: Set(records.map(\.id)))
        }
        guard fresh.account == account, fresh.records == records, fresh.usedShareTolerance == usedShareTolerance else {
            throw Self.changed
        }
    }
}

private struct PositionKey: Hashable {
    let accountID: String
    let assetID: String

    init(_ row: LedgerEntry) {
        accountID = row.accountID
        assetID = row.assetID
    }

    /// Account removal and closed-cycle selection require an unambiguous share history.
    static func advance(_ amount: Decimal, by row: LedgerEntry, precision: SharePrecision) throws -> Decimal {
        if row.tradeType == "DIVIDEND" { return amount }
        guard let kind = TradeKind(rawValue: row.tradeType),
              kind.validPositionEntry(price: row.price, quantity: row.quantity) else {
            throw InvalidChange("「\(row.account)」的 \(row.symbol) 有异常交易，无法确认持仓，请先核对流水。")
        }
        var current = amount, delta = kind.addsShares ? row.quantity : -row.quantity
        var result = Decimal.zero
        guard NSDecimalAdd(&result, &current, &delta, .plain) == .noError else {
            throw InvalidChange("无法精确核对 \(row.symbol) 的份额，已取消删除。")
        }
        if row.tradeType == "SELL" { result = precision.normalized(result, beforeSale: amount) }
        guard result >= 0 else {
            throw InvalidChange("「\(row.account)」的 \(row.symbol) 存在超卖记录，无法确认已清仓。")
        }
        return result
    }
}

extension PortfolioSnapshot {
    /// Allow corrections even when the current or remaining ledger is oversold.
    /// Revalidation under the write lock compares only the rows the user confirmed.
    func deletion(recordIDs: Set<String>) throws -> LedgerDeletion {
        guard !recordIDs.isEmpty else { throw InvalidChange("请先选择要删除的交易。") }
        let selected = records.filter { recordIDs.contains($0.id) }
        guard selected.count == recordIDs.count, Set(selected.map(\.id)) == recordIDs else {
            throw LedgerDeletion.changed
        }
        return LedgerDeletion(account: nil, records: selected, usedShareTolerance: false)
    }

    func deletion(accountID: String) throws -> LedgerDeletion {
        guard let account = accounts.first(where: { $0.id == accountID }) else { throw LedgerDeletion.changed }
        if let future = scheduledRecords.first(where: { $0.accountID == accountID }) {
            throw InvalidChange("「\(future.account)」的 \(future.symbol) 还有未来交易，暂时无法删除账户。")
        }
        let related = records.filter { $0.accountID == accountID }
        guard related.count == account.transactionCount else {
            throw InvalidChange("「\(account.name)」有无法核对资产的流水，已阻止删除账户。请检查导入记录。")
        }

        // The dashboard clamps oversold positions to zero for valuation. Recheck
        // every asset in ledger order before removing an entire account.
        let policies = Dictionary(uniqueKeysWithValues: assets.map { ($0.id, SharePrecision(assetType: $0.assetType)) })
        var balances = [String: Decimal]()
        var usedShareTolerance = false
        for row in related.reversed() {
            guard let policy = policies[row.assetID] else { throw LedgerDeletion.changed }
            let before = balances[row.assetID, default: 0]
            let after = try PositionKey.advance(before, by: row, precision: policy)
            if row.tradeType == "SELL", after == 0, before != row.quantity { usedShareTolerance = true }
            balances[row.assetID] = after
        }
        for row in related {
            let units = balances[row.assetID, default: 0]
            if units != 0 {
                throw InvalidChange("「\(row.account)」仍持有 \(row.symbol) \(units) 份，清仓前不能删除账户。")
            }
        }
        if let live = holdings.first(where: { $0.accountID == accountID && $0.quantity != 0 }) {
            throw InvalidChange("「\(live.account)」仍持有 \(live.symbol) \(live.quantity) 份，不能删除账户。")
        }
        return LedgerDeletion(account: account, records: related, usedShareTolerance: usedShareTolerance)
    }

    /// Include share distributions in a flat-to-flat cycle but exclude cash dividends.
    func closedTrades(containing row: LedgerEntry) -> LedgerDeletion? {
        guard let kind = TradeKind(rawValue: row.tradeType), kind != .dividend else { return nil }
        let target = PositionKey(row)
        let policy = SharePrecision(assetType: assets.first { $0.id == row.assetID }?.assetType)
        var ids = Set<String>()
        var units = Decimal.zero
        for entry in records.reversed() where PositionKey(entry) == target && entry.tradeType != "DIVIDEND" {
            guard let next = try? PositionKey.advance(units, by: entry, precision: policy) else { return nil }
            units = next
            ids.insert(entry.id)
            if units == 0 {
                if ids.contains(row.id) { return try? deletion(recordIDs: ids) }
                ids.removeAll(keepingCapacity: true)
            }
        }
        return nil
    }
}

extension LedgerData {
    mutating func delete(_ plan: LedgerDeletion, at now: Date) throws {
        try plan.validate(in: snapshot(at: now))
        let ids = Set(plan.records.map(\.id))
        trades.removeAll { ids.contains($0.id) }
        if let account = plan.account { accounts.removeAll { $0.id == account.id } }
    }
}

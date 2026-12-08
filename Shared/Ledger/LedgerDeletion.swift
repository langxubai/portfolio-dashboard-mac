import Foundation

/// A preview always identifies the exact ordered rows the user will remove.
/// Never turn a transaction selection into an implicit account-wide delete.
struct LedgerDeletion: Identifiable {
    let id = UUID()
    let account: LedgerAccount?
    let records: [LedgerEntry]
    let usedShareTolerance: Bool
    fileprivate let relatedAccounts: [LedgerAccount]
    fileprivate let relatedRecords: [LedgerEntry]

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
        guard fresh.account == account, fresh.records == records, fresh.usedShareTolerance == usedShareTolerance,
              fresh.relatedAccounts == relatedAccounts, fresh.relatedRecords == relatedRecords else {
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

    /// Deletion must never use the display ledger's forgiving oversell clamp.
    static func advance(_ amount: Decimal, by row: LedgerEntry, precision: SharePrecision,
                        removing: Bool = false) throws -> Decimal {
        if row.tradeType == "DIVIDEND" { return amount }
        guard row.tradeType == "BUY" || row.tradeType == "SELL",
              row.quantity.isFinite, row.quantity > 0, row.price.isFinite, row.price >= 0 else {
            throw InvalidChange("「\(row.account)」的 \(row.symbol) 有异常交易，无法确认持仓，请先核对流水。")
        }
        var current = amount, delta = row.tradeType == "BUY" ? row.quantity : -row.quantity
        var result = Decimal.zero
        guard NSDecimalAdd(&result, &current, &delta, .plain) == .noError else {
            throw InvalidChange("无法精确核对 \(row.symbol) 的份额，已取消删除。")
        }
        if row.tradeType == "SELL" { result = precision.normalized(result, beforeSale: amount) }
        guard result >= 0 else {
            throw InvalidChange(removing
                ? "删除后 \(row.symbol) 会出现卖出超过持有数量的记录。请同时选择对应的买卖。"
                : "「\(row.account)」的 \(row.symbol) 存在超卖记录，无法确认已清仓。")
        }
        return result
    }
}

extension PortfolioSnapshot {
    func deletion(accountID: String) throws -> LedgerDeletion {
        guard let account = accounts.first(where: { $0.id == accountID }) else { throw LedgerDeletion.changed }
        return try checkedDeletion(account: account, selected: records.filter { $0.accountID == accountID })
    }

    func deletion(recordIDs: Set<String>) throws -> LedgerDeletion {
        guard !recordIDs.isEmpty else { throw InvalidChange("请先选择要删除的交易。") }
        let selected = records.filter { recordIDs.contains($0.id) }
        guard selected.count == recordIDs.count else { throw LedgerDeletion.changed }
        return try checkedDeletion(account: nil, selected: selected)
    }

    private func checkedDeletion(account: LedgerAccount?, selected: [LedgerEntry]) throws -> LedgerDeletion {
        var accountIDs = Set(selected.map(\.accountID))
        if let account { accountIDs.insert(account.id) }
        let relatedAccounts = accounts.filter { accountIDs.contains($0.id) }.sorted { $0.id < $1.id }
        guard relatedAccounts.count == accountIDs.count else { throw LedgerDeletion.changed }
        var counts = [String: Int]()
        for row in records + scheduledRecords where accountIDs.contains(row.accountID) {
            counts[row.accountID, default: 0] += 1
        }
        for item in relatedAccounts where counts[item.id, default: 0] != item.transactionCount {
            throw InvalidChange("「\(item.name)」有无法核对资产的流水，已阻止删除。请检查导入记录。")
        }

        let positions = Set(selected.map(PositionKey.init))
        func relevant(_ row: LedgerEntry) -> Bool {
            if let account { return row.accountID == account.id }
            return positions.contains(PositionKey(row))
        }
        if let future = scheduledRecords.first(where: relevant) {
            throw InvalidChange("「\(future.account)」的 \(future.symbol) 还有未来交易，暂时无法删除。")
        }
        let related = records.filter(relevant)
        let policies = Dictionary(uniqueKeysWithValues: assets.map { ($0.id, SharePrecision(assetType: $0.assetType)) })
        let ids = Set(selected.map(\.id))
        var balances = [PositionKey: Decimal]()
        var usedShareTolerance = false
        func replay(_ row: LedgerEntry, removing: Bool) throws {
            let key = PositionKey(row)
            guard let policy = policies[row.assetID] else { throw LedgerDeletion.changed }
            let before = balances[key, default: 0]
            let after = try PositionKey.advance(before, by: row, precision: policy, removing: removing)
            if row.tradeType == "SELL", after == 0, before != row.quantity { usedShareTolerance = true }
            balances[key] = after
        }
        // A zero market value (or no quote at all) says nothing about shares.
        // Reverse the actual ledger order, preserving its tie-breaks for equal times.
        for row in related.reversed() { try replay(row, removing: false) }
        for row in related {
            let units = balances[PositionKey(row), default: 0]
            if units != 0 {
                throw InvalidChange("「\(row.account)」仍持有 \(row.symbol) \(units) 份，清仓前不能删除。")
            }
        }
        // Check the projection too, including the empty-account case.
        if let live = holdings.first(where: { holding in
            guard holding.quantity != 0 else { return false }
            if let account { return holding.accountID == account.id }
            return positions.contains { $0.accountID == holding.accountID && $0.assetID == holding.assetID }
        }) {
            throw InvalidChange("「\(live.account)」仍持有 \(live.symbol) \(live.quantity) 份，不能删除。")
        }

        balances.removeAll(keepingCapacity: true)
        for row in related.reversed() where !ids.contains(row.id) {
            try replay(row, removing: true)
        }
        if let remaining = related.first(where: { balances[PositionKey($0), default: 0] != 0 }) {
            throw InvalidChange("删除后 \(remaining.symbol) 会重新出现持仓。请同时选择对应的买卖。")
        }
        return LedgerDeletion(account: account, records: selected, usedShareTolerance: usedShareTolerance,
                              relatedAccounts: relatedAccounts, relatedRecords: related)
    }

    /// Offer a separate preview of the buys and sells from flat to flat.
    /// Never include a dividend, another account or an earlier round trip.
    func closedTrades(containing row: LedgerEntry) -> LedgerDeletion? {
        guard ["BUY", "SELL"].contains(row.tradeType) else { return nil }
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

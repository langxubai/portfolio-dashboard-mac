import SwiftUI

extension BoardStore {
    nonisolated static func localSnapshot() async throws -> PortfolioSnapshot {
        let db = try LocalDatabase()
        return try db.transaction { try db.ledger().snapshot(at: .now) }
    }

    var automaticHistoryBinding: Binding<Bool> {
        Binding(get: { self.historyAutomatic }, set: { value in
            do {
                var updated = self.historyPreferences
                updated.automatic = value
                try MonitorStore.write(updated, to: HistoryPreferences.filename)
                self.historyPreferences = updated
                if value { self.scheduleHistory() }
                else { self.stopHistory() }
            } catch { self.error = "无法保存自动补齐设置。请检查本机目录权限。" }
        })
    }

    var chartEstimateBinding: Binding<Bool> {
        Binding(get: { self.historyPreferences.estimatesEnabled }, set: { value in
            var updated = self.historyPreferences
            updated.estimateMissingPrices = value
            do {
                try MonitorStore.write(updated, to: HistoryPreferences.filename)
                self.historyPreferences = updated
            } catch { self.error = "无法保存历史估算设置。请检查本机目录权限。" }
        })
    }

    func stopHistory(clear: Bool = false) {
        let interrupted = historyJob
        historyPending = false
        historyGeneration = UUID()
        interrupted?.cancel()
        historyJob = nil
        historyRunning = false
        historyProgress = clear ? nil : HistoryProgress(message: "已暂停补齐，已保存的日价仍然保留。")
        historyRevision = UUID()
        guard !clear, let interrupted else { return }
        let generation = historyGeneration
        Task { [weak self] in
            // Wait for the last in-flight transaction before displaying partial results.
            await interrupted.value
            guard let self, self.isLocal, self.historyGeneration == generation else { return }
            do {
                try await self.recalculateAfterHistory(generation: generation)
                self.historyRevision = UUID()
            } catch {
                if self.historyGeneration == generation {
                    self.error = "已停止。请重新打开本地账本查看已保存的日价。"
                }
            }
        }
    }

    func scheduleHistory() {
        guard isLocal, historyAutomatic, let snapshot,
              snapshot.records.contains(where: { TradeKind(rawValue: $0.tradeType)?.addsShares == true }) else { return }
        if historyRunning { historyPending = true; return }
        updateHistory()
    }

    func updateHistory(only id: String? = nil, force: Bool = false) {
        guard isLocal, snapshot != nil, !historyRunning else { return }
        let generation = UUID()
        historyGeneration = generation
        historyRunning = true
        historyProgress = nil
        historyJob = Task { [weak self] in
            guard let self else { return }
            do {
                let completed = try await HistorySync.run(only: id, force: force, progress: { [weak self] info in
                    await self?.updateProgress(info, generation: generation)
                })
                try Task.checkCancellation()
                // Historical valuation also needs FX for positions already sold.
                // Retain imported rates and only request missing reference currencies.
                let missing = try await Self.missingRates()
                if !missing.isEmpty, let fx = await ReferenceRates.fetch(for: missing) {
                    try Task.checkCancellation()
                    let rates = fx.rates.filter { missing.contains($0.key) && $0.value > 0 }.mapValues { 1 / $0 }
                    try await Self.recordRates(rates, date: fx.date)
                }
                if completed.total > 0 || !missing.isEmpty {
                    try await self.recalculateAfterHistory(generation: generation)
                }
                guard self.historyGeneration == generation else { return }
                self.historyProgress = completed
            } catch {
                guard self.historyGeneration == generation else { return }
                self.historyProgress = HistoryProgress(message: "历史行情未完全更新。\(error.localizedDescription)")
            }
            guard self.historyGeneration == generation else { return }
            self.historyRevision = UUID()
            self.historyJob = nil
            self.historyRunning = false
            if self.historyPending {
                self.historyPending = false
                self.scheduleHistory()
            }
        }
    }

    private func updateProgress(_ info: HistoryProgress, generation: UUID) {
        guard generation == historyGeneration else { return }
        historyProgress = info
        if info.completed > 0 && info.completed % 5 == 0 { historyRevision = UUID() }
    }

    private func recalculateAfterHistory(generation: UUID) async throws {
        // Never replace a newer edit with the result of an earlier read.
        while isLocal && historyGeneration == generation {
            try Task.checkCancellation()
            if busy {
                try await Task.sleep(for: .milliseconds(150))
                continue
            }
            let revision = snapshot?.asOf
            let latest = try await Self.localSnapshot()
            if isLocal && historyGeneration == generation && !busy && revision == snapshot?.asOf {
                snapshot = latest
                return
            }
        }
    }

    private nonisolated static func missingRates() async throws -> Set<String> {
        let database = try LocalDatabase()
        let rows = try database.query("""
            SELECT DISTINCT a.currency FROM assets a JOIN transactions t ON t.asset_id=a.id
            WHERE a.currency <> 'CNY' AND a.asset_type <> 'Custom' AND NOT EXISTS
              (SELECT 1 FROM market_fx_snapshots m WHERE m.base_currency='CNY'
                AND m.target_currency=a.currency AND CAST(m.rate AS REAL)>0)
            """)
        return Set(rows.compactMap { $0["currency"] })
    }

    private nonisolated static func recordRates(_ rates: [String:Decimal], date: String) async throws {
        try Task.checkCancellation()
        try LocalDatabase().cache(quotes: [:], rates: rates, at: .now, rateAsOf: date)
    }
}

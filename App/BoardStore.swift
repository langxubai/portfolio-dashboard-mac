import SwiftUI

@MainActor
final class BoardStore: ObservableObject {
    static let defaultFile = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("finance-board/backend/.env")

    @Published var snapshot: PortfolioSnapshot?
    @Published var connectedFile: URL?
    @Published private(set) var isLocal = false
    @Published var busy = false
    @Published private(set) var saving = false
    @Published private(set) var needsReload = false
    @Published var notice: String?
    @Published var error: String?
    @Published var sourceRevision = UUID()
    @Published var chat = ChatHistory()
    @Published var historyPreferences = HistoryPreferences.read()
    var historyAutomatic: Bool { historyPreferences.automatic }
    @Published var historyProgress: HistoryProgress?
    @Published var historyRevision = UUID()
    @Published var historyRunning = false
    @Published var showHistory = UUID()
    var historyJob: Task<Void, Never>?
    var historyGeneration = UUID()
    var historyPending = false
    private var demoData: LedgerData?
    private var project: URL?

    private struct Source: Codable, Equatable {
        let local: Bool
        let cloudFile: String?
    }

    init() {
        if CommandLine.arguments.contains("--demo") { resetDemo(); return }
        let url = MonitorStore.folder.appendingPathComponent("source.json")
        if FileManager.default.fileExists(atPath: url.path) {
            do {
                let saved = try JSONDecoder().decode(Source.self, from: Data(contentsOf: url))
                if saved.local { isLocal = true }
                else if let path = saved.cloudFile { connectedFile = URL(fileURLWithPath: path) }
                else { resetDemo() }
            } catch {
                resetDemo()
                self.error = "无法读取上次的账本选择。请在「账本与数据」中重新选择，原账本文件仍保留。"
            }
        } else if let path = UserDefaults.standard.string(forKey: "ledgerPath") {
            // Respect an existing user's explicit connection. New installs start offline.
            connectedFile = URL(fileURLWithPath: path)
        } else { isLocal = true }
    }

    private func remember(_ source: Source) throws {
        try MonitorStore.write(source, to: "source.json")
        UserDefaults.standard.removeObject(forKey: "ledgerPath")
    }

    var demo: Bool { !isLocal && connectedFile == nil }
    var sourceName: String { isLocal ? "本地账本" : (demo ? "示例账本" : "共享账本") }
    var alertConnection: AlertConnection? {
        if isLocal, snapshot != nil { return .local }
        guard let file = connectedFile, let host = project?.host?.lowercased(), snapshot != nil else { return nil }
        return AlertConnection(path: file.path, project: host)
    }
    var canEdit: Bool { snapshot != nil && !busy && !needsReload }

    private func resetDemo() {
        let ledger = PortfolioLoader.demoLedger()
        demoData = ledger
        snapshot = ledger.snapshot(at: .now)
        project = nil
        needsReload = false
    }

    @discardableResult
    func useDemo() -> Bool {
        guard !busy else { return false }
        do {
            try detachSharedMonitor(unless: nil)
            try remember(Source(local: false, cloudFile: nil))
        }
        catch {
            self.error = "无法停止共享规则监控，请检查本机设置后再断开。"
            return false
        }
        isLocal = false
        stopHistory(clear: true)
        connectedFile = nil
        resetDemo()
        chat = ChatHistory()
        error = nil
        notice = nil
        sourceRevision = UUID()
        return true
    }

    private func detachSharedMonitor(unless next: AlertConnection?) throws {
        var config = MonitorStore.settings()
        guard let current = config.sharedLedger, current != next else { return }
        config.sharedLedger = nil
        try MonitorStore.saveSettings(config)
    }

    func openLocal(refreshMarket: Bool = false) async {
        guard !busy else { return }
        busy = true
        defer { busy = false }
        error = nil
        notice = nil
        do {
            let latest = try await Task.detached {
                let database = try LocalDatabase()
                return try database.transaction { try database.ledger().snapshot(at: .now) }
            }.value
            try detachSharedMonitor(unless: .local)
            if !isLocal || snapshot == nil { try remember(Source(local: true, cloudFile: nil)) }
            if !isLocal { chat = ChatHistory(); sourceRevision = UUID() }
            isLocal = true
            connectedFile = nil
            project = nil
            demoData = nil
            needsReload = false
            snapshot = latest
            if refreshMarket { await refreshQuotes(latest) }
            scheduleHistory()
        } catch { self.error = error.localizedDescription }
    }

    func sync(file: URL? = nil, refreshMarket: Bool = true) async {
        if file == nil && isLocal { await openLocal(refreshMarket: refreshMarket); return }
        guard !busy, let path = file ?? connectedFile else { return }
        busy = true
        defer { busy = false }
        notice = nil
        error = nil
        do {
            let loaded = try await LedgerProcess.read(file: path)
            let next = loaded.project.host.map { AlertConnection(path: path.path, project: $0.lowercased()) }
            try detachSharedMonitor(unless: next)
            try remember(Source(local: false, cloudFile: path.path))
            var latest = loaded.snapshot
            if connectedFile != path || loaded.project != project {
                chat = ChatHistory()
                sourceRevision = UUID()
            } else if let saved = snapshot {
                latest.preserveQuotes(from: saved)
            }
            project = loaded.project
            needsReload = false
            demoData = nil
            connectedFile = path
            isLocal = false
            stopHistory(clear: true)
            snapshot = latest
            await refreshQuotes(latest)
        } catch {
            self.error = (error as? BoardError)?.message ?? "同步失败，请检查文件和网络连接。"
        }
    }

    func previewTradeEdit(before: LedgerEntry, after: NewTrade) async throws -> [LedgerWarning] {
        guard canEdit else { throw BoardError("请先等待同步完成或刷新账本。") }
        if isLocal {
            return try await Task.detached {
                try LocalDatabase().previewTradeEdit(before: before, after: after)
            }.value
        }
        guard demo, let demoData else { throw BoardError("仅本地和示例账本支持编辑交易。") }
        return try demoData.previewTradeEdit(before: before, after: after, at: .now)
    }

    func save(_ change: LedgerChange) async throws {
        guard canEdit, let current = snapshot else { throw BoardError("请先等待同步完成或刷新账本。") }
        try change.validate(in: current, precision: demo || isLocal ? .local : .shared)
        busy = true
        saving = true
        error = nil
        notice = nil
        defer { busy = false; saving = false }

        if isLocal {
            try await Task.detached { try LocalDatabase().save(change) }.value
            do {
                snapshot = try await Task.detached {
                    let database = try LocalDatabase()
                    return try database.transaction { try database.ledger().snapshot(at: .now) }
                }.value
            } catch {
                needsReload = true
                self.error = "已写入本地账本，暂时无法读回。请重新打开账本核对，勿重复提交。"
                return
            }
        } else if let path = connectedFile {
            guard let project else { throw BoardError("请先重新连接账本。") }
            try await LedgerProcess.write(file: path, project: project, change: change)
            // A failed read after a confirmed write must never reopen the same
            // form for submission. Keep the old snapshot available for review.
            do {
                let loaded = try await LedgerProcess.read(file: path)
                guard loaded.project == project else { throw LedgerIssue.changed }
                var latest = loaded.snapshot
                latest.preserveQuotes(from: current, includeRates: true)
                snapshot = latest
            } catch {
                needsReload = true
                self.error = "已写入账本，暂时无法读回。当前显示保存前的数据，请按 ⌘R 刷新，勿重复提交。"
                return
            }
        } else {
            guard var ledger = demoData else { throw BoardError("请重新打开示例账本。") }
            let now = Date()
            try ledger.apply(change, at: now)
            demoData = ledger
            snapshot = ledger.snapshot(at: now)
        }
        let message: String
        switch change {
        case .createAsset(let asset): message = "已添加资产 · \(asset.symbol) \(asset.name)"
        case .createAccount: message = "已新增账户"
        case .updateAccount: message = "已更新账户"
        case .deleteAccount: message = "已删除空账户"
        case .record: message = "已记入交易，持仓与收益已重算"
        case .updateTrade: message = "已修改交易，持仓与收益已重算"
        }
        notice = demo ? message + " · 示例改动仅保留到本次试用结束" : message
        if isLocal {
            switch change {
            case .record, .updateTrade:
                historyRevision = UUID()
                scheduleHistory()
            default: break
            }
        }
    }

    func delete(_ plan: LedgerDeletion) async throws {
        guard canEdit, let current = snapshot, isLocal || demo else {
            throw BoardError("请先打开本地账本或示例账本，等待同步完成。")
        }
        try plan.validate(in: current)
        busy = true
        saving = true
        error = nil
        notice = nil
        defer { busy = false; saving = false }
        if isLocal {
            try await Task.detached { try LocalDatabase().delete(plan) }.value
            historyRevision = UUID()
            do {
                snapshot = try await Self.localSnapshot()
            } catch {
                needsReload = true
                self.error = "已删除，暂时无法读回本地账本。请按 ⌘R 刷新，勿重复操作。"
                return
            }
        } else {
            guard var ledger = demoData else { throw BoardError("请重新打开示例账本。") }
            let now = Date()
            try ledger.delete(plan, at: now)
            demoData = ledger
            snapshot = ledger.snapshot(at: now)
        }
        let count = plan.records.count
        let action = plan.account.map { count == 0 ? "已删除空账户「\($0.name)」" : "已删除账户「\($0.name)」及 \(count) 笔交易" }
            ?? "已删除 \(count) 笔交易"
        notice = action + (demo ? " · 示例改动仅本次有效" : " · 已重算持仓与收益")
    }

    func saveManualPrice(_ operation: ManualPriceChange) async throws {
        guard isLocal, canEdit, snapshot?.assets.contains(operation.asset) == true else {
            throw BoardError("请打开本地账本，刷新后核对此资产。")
        }
        busy = true
        saving = true
        defer { busy = false; saving = false }
        try await Task.detached { try LocalDatabase().applyManualPrice(operation) }.value
        do {
            snapshot = try await Self.localSnapshot()
            historyRevision = UUID()
            error = nil
            notice = "已更新手工价格，持仓与收益已重算。"
        } catch {
            needsReload = true
            self.error = "价格已保存，请重新打开本地账本核对。"
        }
    }

    private func refreshQuotes(_ base: PortfolioSnapshot) async {
        var latest = base
        let assets = Set(base.holdings.map(\.marketAsset).filter { MarketQuotes.supports($0, includeIntraday: true) })
        async let quotesTask = MarketQuotes.fetch(Array(assets), includeIntraday: true)
        let used = Set(base.records.map(\.assetID))
        // Closed positions can still have profit to translate into CNY.
        let currencies = Set(base.assets.filter { used.contains($0.id) }.map { $0.currency.uppercased() })
        async let fxTask = ReferenceRates.fetch(for: currencies)
        let (quotes, fx) = await (quotesTask, fxTask)
        let rates = fx?.rates.filter { $0.value.isFinite && $0.value > 0 }.mapValues { 1 / $0 } ?? [:]
        var cached = false
        if isLocal {
            do {
                try await Task.detached {
                    try LocalDatabase().cache(quotes: quotes, rates: rates, at: .now, rateAsOf: fx?.date)
                }.value
                latest = try await Self.localSnapshot()
                cached = true
            } catch { self.error = "本轮行情未保存到本地账本。\(error.localizedDescription)" }
        }
        // The database may already have a newer reference rate. Its time
        // ordering wins. In shared mode the update is in memory only.
        if !cached { latest.updateRates(rates) }
        var updated = Set<String>()
        var advanced = Set<String>()
        let prior = Dictionary(base.holdings.compactMap { row in row.quoteDate.map { (row.assetID, $0) } },
                               uniquingKeysWith: max)
        var missingRates = Set<String>()
        for i in latest.holdings.indices {
            var item = latest.holdings[i]
            if item.currency != "CNY", rates[item.currency] == nil { missingRates.insert(item.currency) }
            if let quote = quotes[item.assetID],
               quote.canReplace(price: item.price, date: item.quoteDate, source: item.source, now: .now) {
                item.price = quote.price
                item.source = quote.source
                item.quoteDate = quote.date
                item.quoteDay = nil
                item.stale = !MarketQuotes.isFresh(quote)
                updated.insert(item.assetID)
                if quote.date > (prior[item.assetID] ?? .distantPast) { advanced.insert(item.assetID) }
            } else if assets.contains(item.marketAsset), quotes[item.assetID] == nil {
                item.stale = true
            }
            latest.holdings[i] = item
        }
        latest.asOf = .now
        var freshRates = Set<String>()
        if let fx, let date = LedgerDates.parse(fx.date), latest.asOf.timeIntervalSince(date) <= 5 * 86400 {
            freshRates = Set(fx.rates.filter { $0.value > 0 }.keys)
        }
        latest.reconcileHoldingWarnings(freshRates: freshRates)
        snapshot = latest
        let unavailable = assets.count - updated.count
        var info = isLocal ? "已刷新本地账本" : "已同步账本"
        if !assets.isEmpty { info += " · 取得 \(updated.count)/\(assets.count) 项报价，\(advanced.count) 项行情时间更新" }
        if unavailable > 0 { info += " · 其余保留原行情状态" }
        if let fx { info += " · 参考汇率 \(fx.date)" }
        if !missingRates.isEmpty { info += " · 部分汇率沿用快照或缺失" }
        notice = info
    }
}

private extension PortfolioSnapshot {
    mutating func preserveQuotes(from saved: PortfolioSnapshot, includeRates: Bool = false) {
        let byID = Dictionary(saved.holdings.map { ($0.assetID, $0) }, uniquingKeysWith: { a, _ in a })
        if includeRates { updateRates(saved.ratesToCNY ?? [:]) }
        for index in holdings.indices {
            let row = holdings[index]
            guard let old = byID[row.assetID], old.currency == row.currency, old.symbol == row.symbol,
                  let oldDay = old.quoteDate, oldDay > (row.quoteDate ?? .distantPast) else { continue }
            holdings[index].price = old.price
            holdings[index].quoteDate = oldDay
            holdings[index].quoteDay = old.quoteDay
            holdings[index].source = old.source
            holdings[index].stale = old.stale
        }
        reconcileHoldingWarnings()
    }
}

extension Holding {
    var marketAsset: MarketAsset {
        MarketAsset(id: assetID, symbol: symbol, assetType: assetType, currency: currency)
    }
}

struct ReferenceRates: Decodable {
    let base: String
    let rates: [String: Decimal]
    let date: String

    static func fetch(for currencies: Set<String>) async -> ReferenceRates? {
        let targets = currencies.filter { $0 != "CNY" && $0.range(of: "^[A-Z]{3}$", options: .regularExpression) != nil }
        guard !targets.isEmpty, let url = URL(string: "https://api.frankfurter.dev/v1/latest") else { return nil }
        let query = url.appending(queryItems: [.init(name: "base", value: "CNY"),
                                               .init(name: "symbols", value: targets.sorted().joined(separator: ","))])
        let session = URLSession(configuration: .ephemeral)
        defer { session.finishTasksAndInvalidate() }
        guard let (data, response) = try? await session.data(for: URLRequest(url: query, timeoutInterval: 9)),
              (response as? HTTPURLResponse)?.statusCode == 200,
              let result = try? JSONDecoder().decode(Self.self, from: data), result.base == "CNY" else { return nil }
        return result
    }
}

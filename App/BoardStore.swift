import SwiftUI

@MainActor
final class BoardStore: ObservableObject {
    static let defaultFile = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("finance-board/backend/.env")

    @Published var snapshot: PortfolioSnapshot?
    @Published var connectedFile: URL?
    @Published var busy = false
    @Published private(set) var saving = false
    @Published private(set) var needsReload = false
    @Published var notice: String?
    @Published var error: String?
    @Published var sourceRevision = UUID()
    @Published var chat = ChatHistory()
    private var demoData: LedgerData?
    private var project: URL?

    init() {
        if !CommandLine.arguments.contains("--demo"),
           let path = UserDefaults.standard.string(forKey: "ledgerPath") {
            connectedFile = URL(fileURLWithPath: path)
        } else {
            resetDemo()
        }
    }

    var demo: Bool { connectedFile == nil }
    var alertConnection: AlertConnection? {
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
        do { try detachSharedMonitor(unless: nil) }
        catch {
            self.error = "无法停止共享规则监控，请检查本机设置后再断开。"
            return false
        }
        UserDefaults.standard.removeObject(forKey: "ledgerPath")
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

    func sync(file: URL? = nil) async {
        guard !busy, let path = file ?? connectedFile else { return }
        busy = true
        defer { busy = false }
        notice = nil
        error = nil
        do {
            let loaded = try await LedgerProcess.read(file: path)
            let next = loaded.project.host.map { AlertConnection(path: path.path, project: $0.lowercased()) }
            try detachSharedMonitor(unless: next)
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
            UserDefaults.standard.set(path.path, forKey: "ledgerPath")
            snapshot = latest
            await refreshQuotes(latest)
        } catch {
            self.error = (error as? BoardError)?.message ?? "同步失败，请检查文件和网络连接。"
        }
    }

    func save(_ change: LedgerChange) async throws {
        guard canEdit, let current = snapshot else { throw BoardError("请先等待同步完成或刷新账本。") }
        try change.validate(in: current)
        busy = true
        saving = true
        error = nil
        notice = nil
        defer { busy = false; saving = false }

        if let path = connectedFile {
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
        }
        notice = demo ? message + " · 示例改动仅保留到本次试用结束" : message
    }

    private func refreshQuotes(_ base: PortfolioSnapshot) async {
        var latest = base
        let assets = Set(base.holdings.map(\.marketAsset).filter(MarketQuotes.supports))
        async let quotesTask = MarketQuotes.fetch(Array(assets))
        async let fxTask = ReferenceRates.fetch(for: Set(base.holdings.map(\.currency)))
        let (quotes, fx) = await (quotesTask, fxTask)
        var updated = Set<String>()
        var missingRates = Set<String>()
        for i in latest.holdings.indices {
            var item = latest.holdings[i]
            if item.currency != "CNY" {
                if let rate = fx?.rates[item.currency], rate > 0 {
                    item.fxToCNY = 1 / rate
                } else {
                    missingRates.insert(item.currency)
                }
            }
            if let quote = quotes[item.assetID], quote.date >= (item.quoteDate ?? .distantPast) {
                item.price = quote.price
                item.source = quote.source
                item.quoteDate = quote.date
                item.stale = !MarketQuotes.isFresh(quote)
                updated.insert(item.assetID)
            } else if assets.contains(item.marketAsset) {
                item.stale = true
            }
            latest.holdings[i] = item
        }
        latest.asOf = .now
        snapshot = latest
        let unavailable = assets.count - updated.count
        var info = "已同步账本"
        if !assets.isEmpty { info += " · 已获取 \(updated.count)/\(assets.count) 个标的报价" }
        if unavailable > 0 { info += " · 其余保留原行情状态" }
        if let fx { info += " · 参考汇率 \(fx.date)" }
        if !missingRates.isEmpty { info += " · 部分汇率沿用快照或缺失" }
        notice = info
    }
}

private extension PortfolioSnapshot {
    mutating func preserveQuotes(from saved: PortfolioSnapshot, includeRates: Bool = false) {
        let byID = Dictionary(saved.holdings.map { ($0.assetID, $0) }, uniquingKeysWith: { a, _ in a })
        let rates = Dictionary(saved.holdings.compactMap { row in row.fxToCNY.map { (row.currency, $0) } },
                               uniquingKeysWith: { a, _ in a })
        for index in holdings.indices {
            let row = holdings[index]
            if includeRates, let rate = rates[row.currency] { holdings[index].fxToCNY = rate }
            guard let old = byID[row.assetID], old.currency == row.currency, old.symbol == row.symbol,
                  let oldDay = old.quoteDate, oldDay > (row.quoteDate ?? .distantPast) else { continue }
            holdings[index].price = old.price
            holdings[index].quoteDate = oldDay
            holdings[index].source = old.source
            holdings[index].stale = old.stale
        }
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

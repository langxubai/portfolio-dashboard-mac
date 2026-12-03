import SwiftUI

@MainActor
final class BoardStore: ObservableObject {
    static let defaultFile = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("finance-board/backend/.env")

    @Published var snapshot: PortfolioSnapshot?
    @Published var connectedFile: URL?
    @Published var busy = false
    @Published var notice: String?
    @Published var error: String?
    @Published var sourceRevision = UUID()
    @Published var chat = ChatHistory()

    init() {
        if let path = UserDefaults.standard.string(forKey: "ledgerPath") {
            connectedFile = URL(fileURLWithPath: path)
        } else {
            snapshot = PortfolioLoader.demo()
        }
    }

    var demo: Bool { connectedFile == nil }

    func useDemo() {
        guard !busy else { return }
        UserDefaults.standard.removeObject(forKey: "ledgerPath")
        connectedFile = nil
        snapshot = PortfolioLoader.demo()
        chat = ChatHistory()
        error = nil
        notice = nil
        sourceRevision = UUID()
    }

    func sync(file: URL? = nil) async {
        guard !busy, let path = file ?? connectedFile else { return }
        busy = true
        defer { busy = false }
        notice = nil
        error = nil
        do {
            var latest = try await LedgerProcess.read(file: path)
            if connectedFile != path {
                chat = ChatHistory()
                sourceRevision = UUID()
            } else if let saved = snapshot {
                let byID = Dictionary(saved.holdings.map { ($0.assetID, $0) }, uniquingKeysWith: { a, _ in a })
                for index in latest.holdings.indices {
                    let row = latest.holdings[index]
                    guard let old = byID[row.assetID], old.currency == row.currency, old.symbol == row.symbol,
                          let oldDay = old.quoteDate, oldDay > (row.quoteDate ?? .distantPast) else { continue }
                    latest.holdings[index].price = old.price
                    latest.holdings[index].quoteDate = oldDay
                    latest.holdings[index].source = old.source
                    latest.holdings[index].stale = old.stale
                }
            }
            connectedFile = path
            UserDefaults.standard.set(path.path, forKey: "ledgerPath")
            snapshot = latest
            await refreshQuotes(latest)
        } catch {
            self.error = (error as? BoardError)?.message ?? "同步失败，请检查文件和网络连接。"
        }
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

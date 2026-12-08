import Foundation

struct HistoryProgress {
    var total = 0
    var completed = 0
    var failures = 0
    var received = 0
    var message: String?
    var status: String {
        if let message { return message }
        if total == 0 { return "历史行情已检查，暂无待补日期" }
        let count = "历史行情 \(completed)/\(total) · 收到 \(received) 个日价"
        return failures > 0 ? count + " · \(failures) 项待重试" : count
    }
}

/// Network workers own no database connection. Publish a completed asset in
/// one short write transaction, so an unavailable source never blocks editing.
enum HistorySync {
    typealias Fetch = @Sendable (MarketAsset, String, String) async throws -> HistoryDownload
    private struct Result {
        let asset: LedgerAsset
        var prices = [String: Decimal]()
        var sources = Set<String>()
        var confirmed = [HistoryRangeRequest]()
        var issue: String?
    }

    private static func download(_ row: HistoryRow, fetch: Fetch) async -> Result {
        let item = row.asset
        let market = MarketAsset(id: item.id, symbol: item.symbol, assetType: item.assetType, currency: item.currency)
        var result = Result(asset: item)
        for range in row.ranges.reversed() {
            if Task.isCancelled { break }
            do {
                let response = try await fetch(market, range.from, range.through)
                let valid = response.prices.filter {
                    $0.key >= range.from && $0.key <= range.through && $0.key.count == 10 &&
                        LedgerDates.parse($0.key) != nil && $0.value.isFinite && $0.value > 0
                }
                guard !valid.isEmpty, valid.count == response.prices.count else {
                    throw LocalFailure("未取得有效日价，可能尚未收盘或休市。")
                }
                result.prices.merge(valid) { _, new in new }
                result.sources.insert(response.source)
                result.confirmed.append(range)
            } catch {
                if Task.isCancelled { break }
                // Never store raw request URLs, credentials or provider response bodies.
                let detail = (error as? LocalizedError)?.errorDescription ?? "行情源暂时不可用，请稍后重试。"
                result.issue = "\(range.from) 至 \(range.through) · \(detail.prefix(150))"
                // A holiday or pre-listing gap must not block the rest of the timeline.
                if case HistoryProvider.Failure.empty = error { continue }
                // One failing service should not get dozens of back-to-back requests.
                break
            }
        }
        return result
    }

    static func run(url: URL = LocalDatabase.location, only: String? = nil, force: Bool = false,
                    at now: Date = .now, fetch: @escaping Fetch = { try await HistoryProvider.fetch($0, from: $1, through: $2) },
                    progress: @escaping @Sendable (HistoryProgress) async -> Void = { _ in }) async throws -> HistoryProgress {
        let db = try LocalDatabase(url: url)
        let candidates = try db.historyRows(at: now, force: force).filter {
            $0.asset.assetType != "Custom" && $0.firstTrade != nil && !$0.ranges.isEmpty &&
                (only == nil || $0.id == only)
        }
        var state = HistoryProgress(total: candidates.count)
        await progress(state)
        try await withThrowingTaskGroup(of: Result.self) { group in
            var queue = candidates.makeIterator()
            for _ in 0..<3 {
                guard let row = queue.next() else { break }
                group.addTask { await download(row, fetch: fetch) }
            }
            while let result = try await group.next() {
                try Task.checkCancellation()
                guard result.asset.assetType != "Custom" else { continue }
                let source = result.sources.sorted().joined(separator: " / ")
                try db.storeHistory(asset: result.asset, prices: result.prices,
                                    source: source.isEmpty ? nil : source, issue: result.issue,
                                    at: now, covered: result.confirmed)
                state.completed += 1
                state.received += result.prices.count
                if result.issue != nil { state.failures += 1 }
                await progress(state)
                if let row = queue.next() {
                    group.addTask { await download(row, fetch: fetch) }
                }
            }
        }
        try Task.checkCancellation()
        return state
    }
}

struct HistoryPreferences: Codable {
    var automatic: Bool
    // Older settings contain only the network preference.
    var estimateMissingPrices: Bool? = nil
    var estimatesEnabled: Bool { estimateMissingPrices ?? true }
    static let filename = "history-settings.json"

    static func read() -> Self {
        let path = MonitorStore.folder.appendingPathComponent(filename)
        do { return try JSONDecoder().decode(Self.self, from: Data(contentsOf: path)) }
        catch CocoaError.fileReadNoSuchFile { return Self(automatic: true) }
        catch { return Self(automatic: false) }
    }
}

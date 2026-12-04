import Foundation

extension HistoryProvider {
    static func fund(_ symbol: String, _ start: Date, _ end: Date, _ load: Load) async throws -> HistoryDownload {
        let broad = end.timeIntervalSince(start) > 75 * day
        do {
            let prices = try await (broad ? trend(symbol, start, end, load) : fundPages(symbol, start, end, load))
            return try result(prices, "东方财富单位净值")
        } catch {
            try Task.checkCancellation()
            if case Failure.empty = error, !broad { throw error }
            let original = error
            do {
                let prices = try await (broad ? fundPages(symbol, start, end, load) : trend(symbol, start, end, load))
                return try result(prices, "东方财富单位净值")
            } catch { try Task.checkCancellation(); throw original }
        }
    }

    /// A long initial backfill can take hundreds of paged requests. Read
    /// only the JSON array of NAV observations. Never evaluate JavaScript.
    private static func trend(_ symbol: String, _ start: Date, _ end: Date, _ load: Load) async throws -> Prices {
        struct Entry: Decodable { let x: Int64; let y: Decimal }
        let data = try await load(request("https://fund.eastmoney.com/pingzhongdata/\(symbol).js",
                                         referer: "https://fund.eastmoney.com/"))
        guard let text = String(data: data, encoding: .utf8),
              text.contains("var fS_code = \"\(symbol)\";"), !text.contains("var ishb=true"),
              let marker = text.range(of: "var Data_netWorthTrend = "),
              let stop = text[marker.upperBound...].firstIndex(of: ";") else { throw Failure.inconsistent }
        let entries = try JSONDecoder().decode([Entry].self, from: Data(text[marker.upperBound..<stop].utf8))
        var output = Prices()
        let first = start.formatted(LedgerDates.day), last = end.formatted(LedgerDates.day)
        let format = Date.ISO8601FormatStyle(timeZone: TimeZone(identifier: "Asia/Shanghai")!).year().month().day()
        for entry in entries {
            let timestamp = Date(timeIntervalSince1970: Double(entry.x) / 1000)
            let key = timestamp.formatted(format)
            guard first <= key, key <= last else { continue }
            try store(entry.y, for: key, in: &output)
        }
        return output
    }

    private static func fundPages(_ symbol: String, _ start: Date, _ end: Date, _ load: Load) async throws -> Prices {
        struct Entry: Decodable { let FSRQ, DWJZ: String }
        struct Records: Decodable { let LSJZList: [Entry] }
        struct Page: Decodable {
            let Data: Records
            let ErrCode, PageIndex, PageSize, TotalCount: Int
        }
        var page = 1, total: Int?, output = Prices()
        let first = start.formatted(LedgerDates.day), last = end.formatted(LedgerDates.day)
        repeat {
            let url = "https://api.fund.eastmoney.com/f10/lsjz?fundCode=\(symbol)&pageIndex=\(page)&pageSize=20&startDate=\(first)&endDate=\(last)"
            let data = try await load(request(url, referer: "https://fundf10.eastmoney.com/"))
            let result = try JSONDecoder().decode(Page.self, from: data)
            let entries = result.Data.LSJZList
            guard result.ErrCode == 0, result.PageIndex == page, result.PageSize > 0,
                  result.TotalCount >= 0, result.TotalCount <= 50_000,
                  total == nil || total == result.TotalCount,
                  entries.count == min(result.PageSize, result.TotalCount - output.count)
            else { throw Failure.inconsistent }
            total = result.TotalCount
            for entry in entries {
                guard first <= entry.FSRQ, entry.FSRQ <= last, date(entry.FSRQ) != nil else { throw Failure.inconsistent }
                try store(positive(entry.DWJZ), for: entry.FSRQ, in: &output)
            }
            if output.count == result.TotalCount { return output }
            page += 1
        } while page <= 500
        throw Failure.inconsistent
    }
}

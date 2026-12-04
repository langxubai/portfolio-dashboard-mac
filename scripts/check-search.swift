// Optional live smoke test. Public examples only. Does not open the ledger.
import Foundation

@main
enum SearchCheck {
    static func main() async {
        let cases: [(String, [String])] = [
            ("贵州茅台", ["600519.SS"]), ("腾讯控股", ["0700.HK"]),
            ("000001", ["000001", "000001.SZ"]), ("510300", ["510300.SS"]),
            ("英伟达", ["NVDA"]), ("Apple", ["AAPL"]), ("VOO", ["VOO"]),
            ("110022", ["110022"]), ("00700.HK", ["0700.HK"]),
            ("BTC", ["BTC-USD"]), ("EURUSD", ["EURUSD=X"])
        ]
        var failed = 0
        for (query, expected) in cases {
            do {
                let rows = try await AssetSearch.search(query)
                let passed = Set(expected).isSubset(of: Set(rows.map(\.id))) && Set(rows.map(\.id)).count == rows.count
                if !passed { failed += 1 }
                print(passed ? "PASS" : "CHECK", query, rows.prefix(3).map {
                    [$0.symbol, $0.name, $0.assetType, $0.currency, $0.source].joined(separator: " / ")
                }.joined(separator: " | "))
            } catch {
                failed += 1
                print("CHECK", query, error.localizedDescription)
            }
        }
        if failed != 0 { exit(1) }
    }
}

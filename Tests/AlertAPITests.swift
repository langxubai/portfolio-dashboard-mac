import Foundation
import XCTest
@testable import FinanceCore

private let ruleID = "10000000-aaaa-4000-a000-000000000007"
private let alertAssetID = "20000000-bbbb-4000-a000-000000000008"
private let oldStamp = "2025-01-02T03:04:05.123456+00:00"

final class AlertAPITests: XCTestCase {
    private func api(_ host: String = "mock") throws -> AlertAPI {
        let options = URLSessionConfiguration.ephemeral
        options.protocolClasses = [AlertMock.self]
        let config = DatabaseConfig(baseURL: URL(string: "https://\(host).supabase.co")!, key: "sb_secret_fixture")
        return try AlertAPI(config: config, session: URLSession(configuration: options))
    }

    private func candidate(_ host: String = "mock") -> MonitorRule {
        MonitorRule(id: UUID(uuidString: ruleID)!,
                    asset: MarketAsset(id: alertAssetID, symbol: "DEMO", assetType: "Stock", currency: "USD"),
                    kind: .priceBelow, threshold: 15.25, windowMinutes: 60, cooldownMinutes: 30,
                    project: "\(host).supabase.co")
    }

    private func payload(_ request: URLRequest) throws -> [String: Any] {
        try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(request.httpBody)) as? [String: Any])
    }

    private func query(_ request: URLRequest) throws -> [String: String?] {
        let parts = try XCTUnwrap(URLComponents(url: XCTUnwrap(request.url), resolvingAgainstBaseURL: false))
        return Dictionary(uniqueKeysWithValues: try XCTUnwrap(parts.queryItems).map { ($0.name, $0.value) })
    }

    func testPaginatedEnabledDisabledUnknownAndUnlinkedRules() async throws {
        let rules = try await api().load()
        XCTAssertEqual(rules.map(\.kind), [.priceBelow, .percentUp, .amountDown, .unsupported])
        XCTAssertEqual(rules.map(\.enabled), [true, false, true, true])
        XCTAssertEqual(rules.first?.asset.symbol, "DEMO")
        XCTAssertEqual(rules.first?.project, "mock.supabase.co")
        XCTAssertEqual(rules[1].remoteLastTriggeredRaw, oldStamp)
        XCTAssertEqual(rules[1].remoteLastTriggered, LedgerDates.parse(oldStamp))
        XCTAssertEqual(rules[1].threshold, 5)
        XCTAssertEqual(rules[2].windowMinutes, 15)
        XCTAssertEqual(rules[3].asset.symbol, "资产缺失")
        XCTAssertFalse(rules[3].isUsable)
        XCTAssertEqual(try JSONDecoder().decode([MonitorRule].self, from: JSONEncoder().encode(rules)), rules)
    }

    func testAllConditionEncodingsAndSharedPrecision() throws {
        let client = try api()
        let pairs: [(MonitorKind, String, String)] = [
            (.priceAbove, "TARGET_PRICE", "UP"), (.priceBelow, "TARGET_PRICE", "DOWN"),
            (.percentUp, "CHANGE_PERCENT", "UP"), (.percentDown, "CHANGE_PERCENT", "DOWN"),
            (.amountUp, "CHANGE_ABS", "UP"), (.amountDown, "CHANGE_ABS", "DOWN")
        ]
        for (kind, type, direction) in pairs {
            var rule = candidate()
            rule.kind = kind
            let request = try client.makeRequest(.create(rule)).0
            let fields = try payload(request)
            XCTAssertEqual(request.httpMethod, "POST")
            XCTAssertEqual(fields["id"] as? String, ruleID)
            XCTAssertEqual(fields["asset_id"] as? String, alertAssetID)
            XCTAssertEqual(fields["rule_type"] as? String, type)
            XCTAssertEqual(fields["direction"] as? String, direction)
            XCTAssertEqual(fields["target_value"] as? Double, 15.25)
            XCTAssertEqual(fields["time_window_minutes"] as? Int, kind.isWindowed ? 60 : nil)
            XCTAssertNil(fields["last_triggered_at"])
        }
        var bad = candidate()
        bad.threshold = Decimal(string: "15.12345")!
        XCTAssertThrowsError(try client.makeRequest(.create(bad)))
        XCTAssertThrowsError(try client.makeRequest(.create(candidate("elsewhere"))))
        XCTAssertThrowsError(try client.makeRequest(.remove(candidate())))
        XCTAssertThrowsError(try AlertAPI(config: .init(baseURL: URL(string: "https://host.supabase.co.example.org")!,
                                                      key: "invalid"), session: .shared))
    }

    func testLastTriggerPreconditionsAndRearm() async throws {
        let client = try api()
        let rules = try await client.load()
        let now = try XCTUnwrap(LedgerDates.parse("2025-03-04T08:09:10.125Z"))
        let target = try client.makeRequest(.triggered(rules[0], now)).0
        XCTAssertEqual(target.httpMethod, "PATCH")
        let targetFields = try payload(target)
        XCTAssertEqual(targetFields["is_active"] as? Bool, false)
        XCTAssertEqual(targetFields["last_triggered_at"] as? String, "2025-03-04T08:09:10.125Z")
        let targetQuery = try query(target)
        XCTAssertEqual(targetQuery["id"]!, "eq." + ruleID)
        XCTAssertEqual(targetQuery["time_window_minutes"]!, "is.null")
        XCTAssertEqual(targetQuery["last_triggered_at"]!, "is.null")
        XCTAssertEqual(targetQuery["is_active"]!, "eq.true")
        let rearm = try client.makeRequest(.setEnabled(rules[0], true)).0
        XCTAssertTrue(try payload(rearm)["last_triggered_at"] is NSNull)
        let repeatable = try client.makeRequest(.triggered(rules[2], now)).0
        XCTAssertNil(try payload(repeatable)["is_active"])
        XCTAssertTrue(try XCTUnwrap(repeatable.url).absoluteString.contains("%2B00:00"))
        let fields = try query(repeatable)
        XCTAssertEqual(fields["last_triggered_at"]!, "eq." + oldStamp)
        XCTAssertEqual(fields["rule_type"]!, "eq.CHANGE_ABS")
        XCTAssertEqual(fields["direction"]!, "eq.DOWN")
        XCTAssertEqual(fields["target_value"]!, "eq.2.5")
        XCTAssertEqual(fields["asset_id"]!, "eq." + alertAssetID)
        XCTAssertEqual(fields["cooldown_minutes"]!, "is.null")
        XCTAssertThrowsError(try client.makeRequest(.triggered(rules[1], now)))
        let update = try client.makeRequest(.setEnabled(rules[1], true)).0
        XCTAssertNil(try payload(update)["last_triggered_at"])
        let deletion = try client.makeRequest(.remove(rules[0])).0
        XCTAssertEqual(deletion.httpMethod, "DELETE")
        XCTAssertNil(deletion.httpBody)
        XCTAssertEqual(try query(deletion), targetQuery)
    }

    func testMockedCRUDReceiptsAndIdempotentCreate() async throws {
        let client = try api()
        let rules = try await client.load()
        let first = try XCTUnwrap(rules.first)
        try await client.apply(.create(candidate()))
        try await client.apply(.triggered(first, Date()))
        try await client.apply(.setEnabled(first, false))
        try await client.apply(.remove(first))
        try await api("collision").apply(.create(candidate("collision")))
        var other = candidate("collision")
        other.threshold += 1
        do {
            try await api("collision").apply(.create(other))
            XCTFail("Different fields with the same UUID cannot be a successful replay")
        } catch AlertAPIError.changed {}
    }

    func testStaleWritesAccessAndAmbiguousResponsesAreSafe() async throws {
        for (host, expected) in [("stale", AlertAPIError.changed), ("denied", .access), ("wrong", .unknown),
                                 ("corrupt", .unknown), ("timeout", .unknown)] {
            let client = try api(host)
            let rows = try await client.load()
            do {
                try await client.apply(.remove(rows[0]))
                XCTFail("Expected a safe failure")
            } catch let error as AlertAPIError {
                XCTAssertEqual(error, expected)
                XCTAssertFalse(error.localizedDescription.contains("server-private"))
            }
        }
    }
}

private final class AlertMock: URLProtocol {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    override func startLoading() {
        let url = request.url!
        let host = String(url.host!.split(separator: ".")[0])
        let items = URLComponents(url: url, resolvingAgainstBaseURL: false)!.queryItems!
        XCTAssertEqual(url.path, "/rest/v1/alert_rules")
        XCTAssertEqual(request.value(forHTTPHeaderField: "apikey"), "sb_secret_fixture")
        XCTAssertNil(request.value(forHTTPHeaderField: "Authorization"))
        XCTAssertFalse(url.absoluteString.contains("sb_secret_fixture"))
        var headers: [String: String] = [:]
        var status = 200
        var content: String
        if request.httpMethod == "GET" {
            XCTAssertTrue(items.contains { $0.name == "select" && $0.value!.contains("assets(id,symbol,asset_type,currency)") })
            XCTAssertFalse(items.contains { $0.name == "is_active" })
            let offset = Int(items.first { $0.name == "offset" }!.value!)!
            let asset = #""asset_id":"\#(alertAssetID)","assets":{"id":"\#(alertAssetID)","symbol":"DEMO","asset_type":"Stock","currency":"USD"}"#
            let stamp = #""last_triggered_at":"\#(oldStamp)""#
            if offset == 0 {
                content = #"""
                [{"id":"\#(ruleID)",\#(asset),"rule_type":"TARGET_PRICE","direction":"DOWN","target_value":15.25,"time_window_minutes":null,"is_active":true,"cooldown_minutes":30,"last_triggered_at":null},
                 {"id":"10000000-aaaa-4000-a000-000000000008",\#(asset),"rule_type":"CHANGE_PERCENT","direction":"UP","target_value":5,"time_window_minutes":10,"is_active":false,"cooldown_minutes":60,\#(stamp)}]
                """#
                headers["Content-Range"] = "0-1/4"
            } else {
                XCTAssertEqual(offset, 2)
                content = #"""
                [{"id":"10000000-aaaa-4000-a000-000000000009",\#(asset),"rule_type":"CHANGE_ABS","direction":"DOWN","target_value":2.5,"time_window_minutes":15,"is_active":true,"cooldown_minutes":null,\#(stamp)},
                 {"id":"10000000-aaaa-4000-a000-000000000010","asset_id":null,"assets":null,"rule_type":"OTHER","direction":"UNKNOWN","target_value":3.5,"is_active":true}]
                """#
                headers["Content-Range"] = "2-3/4"
            }
        } else {
            XCTAssertEqual(request.value(forHTTPHeaderField: "Prefer"), "return=representation")
            if request.httpMethod != "POST" {
                XCTAssertTrue(items.contains(.init(name: "id", value: "eq." + ruleID)))
            }
            content = #"[{"id":"\#(ruleID)"}]"#
            switch host {
            case "collision": status = 409
            case "denied": status = 403
            case "timeout": status = 503
            case "stale": content = "[]"
            case "wrong": content = #"[{"id":"\#(alertAssetID)"}]"#
            case "corrupt": content = "server-private"
            default: break
            }
        }
        client?.urlProtocol(self, didReceive: HTTPURLResponse(url: url, statusCode: status,
                                                              httpVersion: nil, headerFields: headers)!,
                            cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(content.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
}

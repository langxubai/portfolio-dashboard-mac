import Foundation
import XCTest
@testable import FinanceCore

private let accountID = "11111111-1111-4111-a111-111111111111"
private let assetID = "22222222-2222-4222-a222-222222222222"
private let tradeID = "33333333-3333-4333-a333-333333333333"
private let emptyAccount = LedgerAccount(id: accountID, name: "日常+A & B", currency: "CNY")
private let renamed = LedgerAccount(id: accountID, name: "新名称", currency: "USD")
private let newAccount = LedgerAccount(id: "44444444-4444-4444-a444-444444444444", name: "新账户", currency: "USD")
private let newAsset = LedgerAsset(id: "55555555-5555-4555-a555-555555555555", symbol: "000011",
                                   name: "测试资产", assetType: "FundCN", currency: "CNY")
private let buy = NewTrade(id: tradeID, accountID: accountID, assetID: assetID, tradeType: "BUY",
                           tradeTime: Date(timeIntervalSince1970: 1_700_000_000),
                           quantity: 3, price: Decimal(string: "19.0234")!)

final class WriterTests: XCTestCase {
    private func writer(_ scenario: String = "ok") throws -> LedgerWriter {
        let settings = URLSessionConfiguration.ephemeral
        settings.protocolClasses = [WriterStub.self]
        let config = DatabaseConfig(baseURL: URL(string: "https://\(scenario).supabase.co")!, key: "sb_secret_test")
        return try LedgerWriter(config: config, session: URLSession(configuration: settings))
    }

    func testLocalCorrectionCannotBuildARemoteRequest() throws {
        let old = LedgerEntry(id: tradeID, accountID: accountID, assetID: assetID, date: buy.tradeTime,
                              account: "本地", symbol: "ONE", name: "一", tradeType: "SELL",
                              currency: "CNY", quantity: 3, price: 1)
        let api = try writer()
        XCTAssertThrowsError(try api.makeRequest(.updateTrade(before: old, after: buy))) { error in
            XCTAssertEqual(error as? LedgerWriteIssue, .rejected)
        }
    }

    func testStrictRootAndPayload() throws {
        for root in ["http://foo.supabase.co", "https://x.supabase.co.example.com",
                     "https://example.com", "https://x.supabase.co:442", "https://x.supabase.co/other"] {
            XCTAssertThrowsError(try LedgerWriter(config: .init(baseURL: URL(string: root)!, key: "test"), session: .shared))
        }
        let api = try writer()
        let request = try api.makeRequest(.record(buy))
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(request.httpBody)) as? [String: Any])
        XCTAssertEqual(Set(object.keys), ["id","trade_type","trade_time","price","quantity","account_id","asset_id"])
        XCTAssertEqual(object["account_id"] as? String, accountID)
        XCTAssertEqual(object["asset_id"] as? String, assetID)
        XCTAssertEqual(object["id"] as? String, tradeID)
        XCTAssertEqual(LedgerDates.parse(object["trade_time"] as? String), buy.tradeTime)
        XCTAssertEqual((object["price"] as? NSNumber)?.stringValue, "19.0234")
        let create = try api.makeRequest(.createAccount(newAccount))
        let account = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(create.httpBody)) as? [String: String])
        XCTAssertEqual(account, ["id": newAccount.id, "name": newAccount.name, "currency": newAccount.currency])
    }

    func testAssetCreateBodyReceiptAndReplay() async throws {
        let api = try writer("asset")
        let change = LedgerChange.createAsset(newAsset)
        let request = try api.makeRequest(change)
        XCTAssertEqual(request.url?.path, "/rest/v1/assets")
        XCTAssertEqual(request.httpMethod, "POST")
        let payload = try JSONDecoder().decode([String: String].self, from: XCTUnwrap(request.httpBody))
        XCTAssertEqual(payload, ["id": newAsset.id, "symbol": "000011", "name": "测试资产",
                                  "asset_type": "FundCN", "currency": "CNY"])
        try await api.apply(change)
        try await writer("saved").apply(.createAsset(.init(id: assetID, symbol: "X", name: "测试",
                                                           assetType: "Stock", currency: "CNY")))
        do {
            try await writer("saved").apply(.createAsset(.init(id: assetID, symbol: "X", name: "改名",
                                                               assetType: "Stock", currency: "CNY")))
            XCTFail("Reusing an ID must not overwrite an asset")
        } catch LedgerWriteIssue.assetConflict {}
    }

    func testAssetCollisionAndUnknownReceipt() async throws {
        let change = LedgerChange.createAsset(newAsset)
        for (route, expected) in [("conflict", LedgerWriteIssue.assetConflict),
                                  ("wrongreceipt", .unknown), ("denied", .denied)] {
            do {
                try await writer(route).apply(change)
                XCTFail("Asset insert should have failed")
            } catch let issue as LedgerWriteIssue { XCTAssertEqual(issue, expected) }
        }
        do {
            try await writer("saved").apply(.createAsset(.init(id: newAsset.id, symbol: "X", name: "测试",
                                                               assetType: "Stock", currency: "CNY")))
            XCTFail("A duplicated symbol must be rejected before POST")
        } catch is InvalidChange {}
    }

    func testCreationRecordAndOptimisticUpdate() async throws {
        let api = try writer()
        try await api.apply(.createAccount(newAccount))
        try await api.apply(.record(buy))
        try await api.apply(.updateAccount(before: emptyAccount, after: renamed))
        do {
            try await writer("stale").apply(.updateAccount(before: emptyAccount, after: renamed))
            XCTFail("An empty PATCH receipt must not count as success")
        } catch LedgerWriteIssue.changed {}
    }

    func testOnlyAtomicDeleteAndNoCascadeFallback() async throws {
        try await writer().apply(.deleteAccount(emptyAccount))
        for (route, expected) in [("missing", LedgerWriteIssue.missingDeleteFunction), ("changed", .changed)] {
            do {
                try await writer(route).apply(.deleteAccount(emptyAccount))
                XCTFail("Missing RPC or stale account accepted")
            } catch let issue as LedgerWriteIssue { XCTAssertEqual(issue, expected) }
        }
        do {
            try await writer("saved").apply(.deleteAccount(emptyAccount))
            XCTFail("Fresh preflight should have found a trade")
        } catch is InvalidChange {}
    }

    func testIdempotentReplayAndSanitizedAmbiguousResults() async throws {
        try await writer("saved").apply(.record(buy))
        for (route, expected) in [("ambiguous", LedgerWriteIssue.unknown), ("denied", .denied),
                                  ("conflict", .changed), ("wrongreceipt", .unknown)] {
            do {
                try await writer(route).apply(.record(buy))
                XCTFail("Unexpected success")
            } catch let issue as LedgerWriteIssue {
                XCTAssertEqual(issue, expected)
                XCTAssertFalse(issue.localizedDescription.contains("private-server-detail"))
            }
        }
    }
}

// Each scenario has its own URL host and session. No mutable globals or real requests.
private final class WriterStub: URLProtocol {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    override func startLoading() {
        let url = request.url!
        let route = String(url.host!.split(separator: ".")[0])
        let path = url.lastPathComponent
        XCTAssertEqual(request.value(forHTTPHeaderField: "apikey"), "sb_secret_test")
        XCTAssertNil(request.value(forHTTPHeaderField: "Authorization"))
        XCTAssertFalse(url.absoluteString.contains("sb_secret_test"))
        var status = 200
        var headers = ["Content-Type": "application/json"]
        var body: String
        if request.httpMethod == "GET" {
            if route == "asset" { XCTAssertEqual(path, "assets") }
            switch path {
            case "accounts": body = #"[{"id":"\#(accountID)","name":"日常+A & B","currency":"CNY"}]"#
            case "assets": body = #"[{"id":"\#(assetID)","symbol":"X","name":"测试","asset_type":"Stock","currency":"CNY"}]"#
            case "transactions":
                body = route == "saved"
                    ? #"[{"id":"\#(tradeID)","account_id":"\#(accountID)","asset_id":"\#(assetID)","trade_type":"BUY","trade_time":"2023-11-14T22:13:20Z","quantity":3,"price":19.0234}]"#
                    : "[]"
            default: XCTFail("Unexpected read"); body = "[]"
            }
            headers["Content-Range"] = body == "[]" ? "*/0" : "0-0/1"
        } else {
            XCTAssertNotEqual(route, "saved", "Replays and nonempty deletion attempts must not write")
            XCTAssertNotEqual(request.httpMethod, "DELETE")
            if path == "finance_board_delete_empty_account" {
                XCTAssertEqual(url.path, "/rest/v1/rpc/finance_board_delete_empty_account")
                XCTAssertEqual(request.httpMethod, "POST")
                body = route == "changed" ? "false" : "true"
                if route == "missing" { status = 404 }
            } else {
                XCTAssertEqual(request.value(forHTTPHeaderField: "Prefer"), "return=representation")
                if request.httpMethod == "PATCH" {
                    XCTAssertEqual(path, "accounts")
                    let items = URLComponents(url: url, resolvingAgainstBaseURL: false)!.queryItems!
                    XCTAssertTrue(items.contains(.init(name: "id", value: "eq." + accountID)))
                    XCTAssertTrue(items.contains(.init(name: "name", value: "eq." + emptyAccount.name)))
                    XCTAssertTrue(items.contains(.init(name: "currency", value: "eq.CNY")))
                    XCTAssertTrue(url.absoluteString.contains("%2B"))
                    body = route == "stale" ? "[]" : #"[{"id":"\#(accountID)"}]"#
                } else {
                    XCTAssertEqual(request.httpMethod, "POST")
                    XCTAssertTrue(["accounts", "assets", "transactions"].contains(path))
                    status = 201
                    let id = path == "accounts" || route == "wrongreceipt" ? newAccount.id
                        : (path == "assets" ? newAsset.id : tradeID)
                    body = #"[{"id":"\#(id)"}]"#
                }
                if let code = ["denied": 403, "conflict": 409, "ambiguous": 503][route] {
                    status = code
                    body = "private-server-detail"
                }
            }
        }
        let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: headers)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(body.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
}

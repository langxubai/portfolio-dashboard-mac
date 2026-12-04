import XCTest
@testable import FinanceCore

final class AlertArchiveTests: XCTestCase {
    private let time = Date(timeIntervalSince1970: 1_800_000_000)
    private let project = "example.supabase.co"

    func testRearmedLocalRuleRetainsItsTimeline() {
        var local = rule
        local.project = nil
        let id = local.id
        local.rearmLocal()
        let second = local.id
        local.rearmLocal()
        XCTAssertEqual(local.historyID, id)
        XCTAssertNotEqual(local.id, second)
        XCTAssertNotEqual(second, id)
    }
    private var rule: MonitorRule {
        .init(asset: .init(id: "x", symbol: "TEST", assetType: "Stock", currency: "USD"), kind: .priceAbove,
              threshold: 100, project: project, remoteLastTriggered: time)
    }

    func testObservationKeepsEarlierConditionAcrossRenameAndRemoval() throws {
        var archive = AlertArchive()
        var old = rule
        XCTAssertTrue(archive.observe([old]))
        old.threshold = 120
        XCTAssertFalse(archive.observe([old]))
        old.remoteLastTriggered = time.addingTimeInterval(3600)
        XCTAssertTrue(archive.observe([old]))
        XCTAssertFalse(archive.observe([]))
        let afterRestart = try JSONDecoder().decode(AlertArchive.self, from: JSONEncoder().encode(archive))
        let history = afterRestart.timeline(project: project, journal: [])
        XCTAssertEqual(history.map(\.rule.threshold), [120, 100])
        XCTAssertTrue(history.allSatisfy { $0.outcome == .remote && $0.quote == nil })
        XCTAssertTrue(afterRestart.timeline(project: "another.supabase.co", journal: []).isEmpty)
    }

    func testDeduplicatesRemoteEchoButKeepsFailedAttemptAndLocalEvidence() {
        let shared = rule
        var archive = AlertArchive()
        archive.observe([shared])
        let quote = MarketQuote(price: 101, date: time, source: "test")
        let events = [AlertOutcome.failed, .accepted, .remote].map {
            AlertEvent(rule: shared, at: time.addingTimeInterval(0.0005), quote: quote, baseline: nil, outcome: $0)
        }
        let result = archive.timeline(project: project, journal: events)
        XCTAssertEqual(result.count, 2)
        XCTAssertTrue(result.contains(where: { $0.outcome == .failed }))
        XCTAssertEqual(result.first(where: { $0.outcome == .accepted })?.quote, quote)
    }

    func testReceiptCompletesOnlyMatchingEventAndSupportsRearm() {
        var first = rule
        first.remoteLastTriggered = nil
        first.remoteFields = AlertRemoteFields(ruleType: "TARGET_PRICE", direction: "UP", assetId: "x",
                                              timeWindowMinutes: nil, cooldownMinutes: nil, isActive: true)
        var engine = MonitorEngine(status: MonitorStatus())
        engine.status.observeShared([first], at: time)
        let quote = MarketQuote(price: 102, date: time, source: "test")
        engine.attempt(first, quote: quote, outcome: .writebackFailed, at: time)
        engine.status.confirmWriteback(first, at: time)
        XCTAssertEqual(engine.status.history.first?.outcome, .accepted)
        XCTAssertEqual(engine.status.sharedRules.first?.enabled, false)
        XCTAssertEqual(engine.status.sharedRules.first?.remoteFields?.isActive, false)
        XCTAssertEqual(engine.status.sharedRules.first?.remoteLastTriggered, time)
        engine.status.observeShared([first], at: time.addingTimeInterval(1))
        XCTAssertNil(engine.status.lastTriggered[first.id])
        XCTAssertEqual(engine.status.history.count, 1)
    }

    func testPermissionDeniedDedupIsScopedToTickAndOutcome() {
        var engine = MonitorEngine(status: MonitorStatus())
        let item = rule
        let quote = MarketQuote(price: 102, date: time, source: "test")
        engine.attempt(item, quote: quote, outcome: .denied, at: time)
        engine.attempt(item, quote: quote, outcome: .denied, at: time.addingTimeInterval(10))
        XCTAssertEqual(engine.status.history.count, 1)
        engine.attempt(item, quote: quote, outcome: .accepted, at: time.addingTimeInterval(20))
        XCTAssertEqual(engine.status.history.map(\.outcome), [.accepted, .denied])
    }

    func testConfigRefusesRepointedProjectWithoutPersistingKeys() throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: file) }
        let connection = AlertConnection(path: file.path, project: project)
        let fields = "SUPABASE_URL=https://example.supabase.co\nSUPABASE_SERVICE_KEY=not-real-test-key"
        try fields.write(to: file, atomically: true, encoding: .utf8)
        XCTAssertEqual(try connection.config().baseURL.host, project)
        let bytes = try JSONEncoder().encode(MonitorSettings(enabled: true, sharedLedger: connection))
        XCTAssertFalse(String(decoding: bytes, as: UTF8.self).contains("not-real-test-key"))
        try fields.replacingOccurrences(of: "example", with: "another").write(to: file, atomically: true, encoding: .utf8)
        XCTAssertThrowsError(try connection.config())
    }
}

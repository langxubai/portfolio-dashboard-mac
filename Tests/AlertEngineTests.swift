import XCTest
@testable import FinanceCore

final class AlertEngineTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)
    private let asset = MarketAsset(id: "x", symbol: "AAPL", assetType: "Stock", currency: "USD")

    private func sample(_ value: Decimal, _ offset: TimeInterval = 0) -> MarketQuote {
        MarketQuote(price: value, date: now.addingTimeInterval(offset), source: "腾讯行情")
    }

    private func shared(_ kind: MonitorKind = .priceAbove) -> MonitorRule {
        MonitorRule(asset: asset, kind: kind, threshold: 5, windowMinutes: 60, cooldownMinutes: 5,
                    project: "example.supabase.co")
    }

    func testLocalImportDoesNotInheritCloudRuntimeForIdenticalIDs() {
        let cloud = shared()
        var local = cloud
        local.project = "local"
        var state = MonitorStatus()
        state.observeShared([cloud], at: now)
        state.lastTriggered[cloud.id] = now
        state.triggeredQuoteDates[cloud.id] = now
        state.quotes[cloud.asset.id] = sample(12)
        state.history = [.init(rule: cloud, at: now, quote: sample(12), baseline: nil, outcome: .accepted)]
        state.observeShared([local], at: now)
        XCTAssertNil(state.lastTriggered[local.id])
        XCTAssertNil(state.triggeredQuoteDates[local.id])
        XCTAssertNil(state.quotes[local.asset.id])
        XCTAssertEqual(state.history.first?.rule.project, cloud.project)
    }

    func testAmountAndPercentageUseDifferentUnitsAndPreserveMatchedEvidence() throws {
        for (kind, value) in [(MonitorKind.amountUp, 205), (.amountDown, 195)] {
            let amount = shared(kind)
            let percent = shared(kind == .amountUp ? .percentUp : .percentDown)
            let settings = MonitorSettings(enabled: true, rules: [amount, percent])
            var engine = MonitorEngine(status: MonitorStatus())
            let old = sample(200, -3600)
            let fresh = sample(Decimal(value))
            engine.record(["x": old], settings: settings, now: old.date)
            engine.record(["x": fresh], settings: settings, now: now)
            XCTAssertTrue(engine.matches(amount, quote: fresh, settings: settings, now: now))
            XCTAssertFalse(engine.matches(percent, quote: fresh, settings: settings, now: now))
            XCTAssertTrue(amount.conditionText.contains("5 USD"))
            XCTAssertTrue(percent.conditionText.contains("5%"))
            engine.attempt(amount, quote: fresh, outcome: .accepted, at: now)
            engine.record([:], settings: MonitorSettings(enabled: true), now: now)
            let status = try JSONDecoder().decode(MonitorStatus.self, from: JSONEncoder().encode(engine.status))
            XCTAssertEqual(status.history.first?.baseline, old)
            XCTAssertEqual(status.history.first?.quote, fresh)
            XCTAssertEqual(status.history.first?.rule, amount)
            XCTAssertTrue(status.samples.isEmpty)
        }
        XCTAssertFalse(shared(.unsupported).isUsable)
    }

    func testFailedAndDeniedAttemptsRetryButAcceptedWritebackFailureDoesNot() {
        let rule = shared()
        let settings = MonitorSettings(enabled: true, rules: [rule])
        var engine = MonitorEngine(status: MonitorStatus())
        let fresh = sample(10)
        engine.status.observeShared([rule], at: now)
        engine.record(["x": fresh], settings: settings, now: now)
        for outcome in [AlertOutcome.failed, .denied] {
            engine.attempt(rule, quote: fresh, outcome: outcome, at: now)
            XCTAssertNil(engine.status.lastTriggered[rule.id])
            XCTAssertTrue(engine.matches(rule, quote: fresh, settings: settings, now: now))
        }
        engine.attempt(rule, quote: fresh, outcome: .writebackFailed, at: now)
        // A failed cloud refresh can skip a poll, without forgetting delivery.
        engine.record([:], settings: MonitorSettings(enabled: true), now: now)
        engine.status.observeShared([rule], at: now)
        XCTAssertTrue(engine.activeRules(in: settings).isEmpty)
        XCTAssertEqual(engine.status.history.map(\.outcome), [.writebackFailed, .denied, .failed])
        var disabled = rule
        disabled.enabled = false
        engine.status.observeShared([disabled], at: now)
        engine.status.observeShared([rule], at: now)
        XCTAssertEqual(engine.activeRules(in: settings), [rule])
    }

    func testCloudCooldownAndQuoteDateApplyEvenToReenabledTargets() {
        for kind in [MonitorKind.priceAbove, .percentUp, .amountUp] {
            var rule = shared(kind)
            rule.remoteLastTriggered = now.addingTimeInterval(-60)
            let settings = MonitorSettings(enabled: true, rules: [rule])
            var engine = MonitorEngine(status: MonitorStatus())
            let old = sample(100, -3600)
            engine.record(["x": old], settings: settings, now: old.date)
            let fresh = sample(110)
            engine.record(["x": fresh], settings: settings, now: now)
            XCTAssertFalse(engine.matches(rule, quote: fresh, settings: settings, now: now))
            XCTAssertTrue(engine.matches(rule, quote: fresh, settings: settings, now: now.addingTimeInterval(240)))
            rule.cooldownMinutes = 0
            rule.remoteLastTriggered = now
            XCTAssertFalse(engine.matches(rule, quote: fresh, settings: settings, now: now))
        }
    }

    func testObservedRemoteDoesNotInventPricesOrDuplicateOurNotification() throws {
        var rule = shared()
        var engine = MonitorEngine(status: MonitorStatus())
        let quote = sample(10)
        engine.attempt(rule, quote: quote, outcome: .accepted, at: now)
        rule.remoteLastTriggered = now.addingTimeInterval(-0.0004)
        engine.status.observeShared([rule], at: now)
        XCTAssertEqual(engine.status.history.map(\.outcome), [.accepted])
        rule.remoteLastTriggered = now.addingTimeInterval(600)
        engine.status.observeShared([rule], at: now.addingTimeInterval(620))
        engine.status.observeShared([rule], at: now.addingTimeInterval(660))
        let first = try XCTUnwrap(engine.status.history.first)
        XCTAssertEqual(first.at, rule.remoteLastTriggered)
        XCTAssertEqual(first.outcome, .remote)
        XCTAssertNil(first.quote)
        XCTAssertNil(first.baseline)
        XCTAssertEqual(engine.status.history.count, 2)
        XCTAssertEqual(engine.status.sharedSyncedAt, now.addingTimeInterval(660))
        rule.remoteLastTriggered = nil
        engine.status.observeShared([rule], at: now.addingTimeInterval(700))
        XCTAssertNil(engine.status.lastTriggered[rule.id])
        XCTAssertNil(engine.status.triggeredQuoteDates[rule.id])
        XCTAssertEqual(engine.status.history.count, 2)
    }

    func testLegacyJournalAndSettingsRecoverOnceWithoutGuessingQuote() throws {
        let id = UUID()
        let config = Data("""
        {"enabled":true,"intervalMinutes":5,"rules":[{"id":"\(id.uuidString)","enabled":true,
        "asset":{"id":"x","symbol":"AAPL","assetType":"Stock","currency":"USD"},
        "kind":"priceAbove","threshold":5,"windowMinutes":60,"cooldownMinutes":60}]}
        """.utf8)
        let settings = try JSONDecoder().decode(MonitorSettings.self, from: config)
        XCTAssertNil(settings.sharedLedger)
        let journal = Data("""
        {"message":"old","quotes":{"x":{"price":123,"date":999,"source":"腾讯行情"}},
         "samples":{},"triggeredQuoteDates":["\(id.uuidString)",123],"lastTriggered":["\(id.uuidString)",456]}
        """.utf8)
        var status = try JSONDecoder().decode(MonitorStatus.self, from: journal)
        XCTAssertTrue(status.history.isEmpty)
        XCTAssertTrue(status.sharedRules.isEmpty)
        status.recoverLegacy(settings.rules)
        status.recoverLegacy(settings.rules)
        XCTAssertEqual(status.history.count, 1)
        XCTAssertNil(status.history.first?.quote)
        XCTAssertEqual(status.history.first?.outcome, .accepted)
        XCTAssertEqual(status.history.first?.at, Date(timeIntervalSinceReferenceDate: 456))
        XCTAssertTrue(MonitorEngine(status: status).activeRules(in: settings).isEmpty)
    }

    func testJournalKeepsNewestFiveHundredEventsAcrossProjects() {
        var status = MonitorStatus()
        let rule = shared()
        status.history = (0..<520).map { index in
            AlertEvent(rule: rule, at: now.addingTimeInterval(TimeInterval(index)),
                       quote: nil, baseline: nil, outcome: .remote)
        }
        XCTAssertEqual(status.history.count, 500)
        XCTAssertEqual(status.history.last?.at, now.addingTimeInterval(20))
        var other = rule
        other.project = "different.supabase.co"
        other.remoteLastTriggered = now.addingTimeInterval(519)
        status.observeShared([other], at: now.addingTimeInterval(520))
        XCTAssertEqual(status.history.filter { $0.at == other.remoteLastTriggered }.count, 2)
        XCTAssertEqual(status.history.count, 500)
    }
}

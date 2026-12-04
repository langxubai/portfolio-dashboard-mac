import Foundation

/// Pure decision logic. A match is a candidate until the notification center accepts it.
struct MonitorEngine {
    var status: MonitorStatus

    func activeRules(in settings: MonitorSettings) -> [MonitorRule] {
        guard settings.enabled else { return [] }
        return settings.rules.filter {
            $0.isUsable && ($0.kind.isWindowed || status.lastTriggered[$0.id] == nil)
        }
    }

    mutating func record(_ updates: [String: MarketQuote], settings: MonitorSettings, now: Date) {
        // A failed shared refresh omits its rules from this poll. Retain
        // previous delivery guards so a subsequent reconnect cannot refire.
        let ruleIDs = Set((settings.rules + status.sharedRules).map(\.id))
        let keys = Set(settings.rules.map(\.asset.id))
        status.lastTriggered = status.lastTriggered.filter { ruleIDs.contains($0.key) }
        status.triggeredQuoteDates = status.triggeredQuoteDates.filter { ruleIDs.contains($0.key) }
        status.quotes = status.quotes.filter { keys.contains($0.key) }
        let cutoff = now.addingTimeInterval(-25 * 3600)
        let historyKeys = Set(settings.rules.filter { $0.kind.isWindowed && $0.isUsable }.map(\.asset.id))
        status.samples = status.samples.filter { historyKeys.contains($0.key) }
        for key in historyKeys {
            status.samples[key] = (status.samples[key] ?? []).filter { $0.date >= cutoff }
        }

        for (key, quote) in updates where keys.contains(key) {
            guard MarketQuotes.isFresh(quote, now: now),
                  quote.date > (status.quotes[key]?.date ?? .distantPast) else { continue }
            status.quotes[key] = quote
            guard historyKeys.contains(key) else { continue }
            if let latest = status.samples[key]?.last,
               Int(latest.date.timeIntervalSince1970 / 60) == Int(quote.date.timeIntervalSince1970 / 60) {
                status.samples[key]?.removeLast()
            }
            status.samples[key, default: []].append(quote)
        }
        status.lastCheck = now
    }

    func matches(_ rule: MonitorRule, quote: MarketQuote, settings: MonitorSettings, now: Date) -> Bool {
        guard settings.enabled, rule.isUsable, MarketQuotes.isFresh(quote, now: now),
              status.quotes[rule.asset.id] == quote else { return false }
        let local = status.lastTriggered[rule.id]
        if let last = local {
            guard rule.kind.isWindowed,
                  now.timeIntervalSince(last) >= TimeInterval(rule.cooldownMinutes) * 60,
                  quote.date > (status.triggeredQuoteDates[rule.id] ?? last) else { return false }
        }
        // Remote triggers have no known quote timestamp. Only a newer quote
        // can be used after their cooldown. Locally accepted events have an
        // exact quote timestamp, even when quotes arrive with a market delay.
        if let last = rule.remoteLastTriggered,
           local == nil || last.timeIntervalSince(local ?? .distantPast) > 0.001 {
            guard now.timeIntervalSince(last) >= TimeInterval(max(0, rule.cooldownMinutes)) * 60,
                  quote.date > last else { return false }
        }
        switch rule.kind {
        case .priceAbove: return quote.price >= rule.threshold
        case .priceBelow: return quote.price <= rule.threshold
        case .unsupported: return false
        case .percentUp, .percentDown, .amountUp, .amountDown:
            let tolerance = min(TimeInterval(rule.windowMinutes * 15), TimeInterval(settings.effectiveInterval * 30 + 30))
            guard let baseline = baseline(for: rule, quote: quote),
                  abs(quote.date.timeIntervalSince(baseline.date) - TimeInterval(rule.windowMinutes * 60)) <= tolerance,
                  baseline.price > 0, baseline.source == quote.source else { return false }
            let delta = quote.price - baseline.price
            if rule.kind == .amountUp { return delta >= rule.threshold }
            if rule.kind == .amountDown { return delta <= -rule.threshold }
            // Compare before dividing, so a threshold exactly at a decimal edge is included.
            let change = delta * 100
            let threshold = rule.threshold * baseline.price
            return rule.kind == .percentUp ? change >= threshold : change <= -threshold
        }
    }

    private func baseline(for rule: MonitorRule, quote: MarketQuote) -> MarketQuote? {
        guard rule.kind.isWindowed else { return nil }
        let target = quote.date.addingTimeInterval(-TimeInterval(rule.windowMinutes) * 60)
        return status.samples[rule.asset.id]?.min {
            abs($0.date.timeIntervalSince(target)) < abs($1.date.timeIntervalSince(target))
        }
    }

    /// Call only for a matched rule. Keep immutable details even if the rule
    /// is later removed, edited or rearmed with a new identifier.
    mutating func attempt(_ rule: MonitorRule, quote: MarketQuote, outcome: AlertOutcome, at date: Date) {
        // Repeated polls of the very same tick while permission is denied are
        // one incident. A changed outcome for that tick still gets a new row.
        if outcome == .denied, let recent = status.history.first(where: {
            $0.rule.project == rule.project && $0.rule.id == rule.id
        }), recent.outcome == .denied, recent.quote == quote { return }
        let event = AlertEvent(rule: rule, at: date, quote: quote, baseline: baseline(for: rule, quote: quote),
                               outcome: outcome)
        if outcome == .accepted || outcome == .writebackFailed {
            accepted(rule, quote: quote, at: date)
        }
        status.history = [event] + status.history
    }

    mutating func accepted(_ rule: MonitorRule, quote: MarketQuote, at date: Date) {
        status.lastTriggered[rule.id] = date
        status.triggeredQuoteDates[rule.id] = quote.date
    }
}

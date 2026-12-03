import Foundation

/// Pure decision logic. A match is a candidate until the notification center accepts it.
struct MonitorEngine {
    var status: MonitorStatus

    func activeRules(in settings: MonitorSettings) -> [MonitorRule] {
        guard settings.enabled else { return [] }
        return settings.rules.filter {
            $0.isUsable && ($0.kind.isPercentage || status.lastTriggered[$0.id] == nil)
        }
    }

    mutating func record(_ updates: [String: MarketQuote], settings: MonitorSettings, now: Date) {
        let ruleIDs = Set(settings.rules.map(\.id))
        let keys = Set(settings.rules.map(\.asset.id))
        status.lastTriggered = status.lastTriggered.filter { ruleIDs.contains($0.key) }
        status.triggeredQuoteDates = status.triggeredQuoteDates.filter { ruleIDs.contains($0.key) }
        status.quotes = status.quotes.filter { keys.contains($0.key) }
        let cutoff = now.addingTimeInterval(-25 * 3600)
        let historyKeys = Set(settings.rules.filter { $0.kind.isPercentage && $0.isUsable }.map(\.asset.id))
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
        if let last = status.lastTriggered[rule.id] {
            guard rule.kind.isPercentage,
                  now.timeIntervalSince(last) >= TimeInterval(rule.cooldownMinutes) * 60,
                  quote.date > (status.triggeredQuoteDates[rule.id] ?? last) else { return false }
        }
        switch rule.kind {
        case .priceAbove: return quote.price >= rule.threshold
        case .priceBelow: return quote.price <= rule.threshold
        case .percentUp, .percentDown:
            let window = TimeInterval(rule.windowMinutes * 60)
            let target = quote.date.addingTimeInterval(-window)
            let tolerance = min(window / 4, TimeInterval(settings.effectiveInterval * 30 + 30))
            let candidates = status.samples[rule.asset.id] ?? []
            guard let baseline = candidates.min(by: {
                abs($0.date.timeIntervalSince(target)) < abs($1.date.timeIntervalSince(target))
            }), abs(baseline.date.timeIntervalSince(target)) <= tolerance,
                  baseline.price > 0, baseline.source == quote.source else { return false }
            // Compare before dividing, so a threshold exactly at a decimal edge is included.
            let change = (quote.price - baseline.price) * 100
            let threshold = rule.threshold * baseline.price
            return rule.kind == .percentUp ? change >= threshold : change <= -threshold
        }
    }

    mutating func accepted(_ rule: MonitorRule, quote: MarketQuote, at date: Date) {
        status.lastTriggered[rule.id] = date
        status.triggeredQuoteDates[rule.id] = quote.date
    }
}

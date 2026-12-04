import Foundation

extension MonitorStatus {
    /// Mark the exact event whose network receipt was verified. The local journal
    /// was already saved immediately after macOS accepted the notification.
    mutating func confirmWriteback(_ rule: MonitorRule, at date: Date) {
        guard let project = rule.project else { return }
        var events = history
        if let index = events.firstIndex(where: {
            $0.rule.id == rule.id && $0.rule.project == project && $0.at == date && $0.outcome == .writebackFailed
        }) {
            events[index].outcome = .accepted
            history = events
        }
        if let index = sharedRules.firstIndex(where: { $0.project == project && $0.id == rule.id }) {
            var copy = sharedRules
            copy[index].remoteLastTriggered = date
            copy[index].remoteLastTriggeredRaw = Date.ISO8601FormatStyle(includingFractionalSeconds: true).format(date)
            if !rule.kind.isWindowed {
                copy[index].enabled = false
                copy[index].remoteFields?.isActive = false
            }
            sharedRules = copy
        }
    }
}

/// The dashboard owns this archive; the menu bar helper owns monitor-status.json.
/// Reading a rule multiple times is not evidence of multiple notifications.
struct AlertArchive: Codable {
    private(set) var observations: [AlertEvent] = []
    static let filename = "shared-alert-observations.json"

    static func read() throws -> AlertArchive {
        do {
            let url = MonitorStore.folder.appendingPathComponent(filename)
            return try JSONDecoder().decode(Self.self, from: Data(contentsOf: url))
        } catch CocoaError.fileReadNoSuchFile { return AlertArchive() }
    }

    @discardableResult
    mutating func observe(_ rules: [MonitorRule]) -> Bool {
        var changed = false
        for rule in rules where rule.project != nil {
            guard let at = rule.remoteLastTriggered, !observations.contains(where: {
                $0.rule.project == rule.project && $0.rule.id == rule.id && abs($0.at.timeIntervalSince(at)) <= 0.001
            }) else { continue }
            observations.append(AlertEvent(rule: rule, at: at, quote: nil, baseline: nil, outcome: .remote))
            changed = true
        }
        if changed { observations = Array(observations.sorted { $0.at > $1.at }.prefix(500)) }
        return changed
    }

    func timeline(project: String, journal: [AlertEvent]) -> [AlertEvent] {
        let entries = journal.filter { $0.rule.project == project }
        var result = entries.filter { $0.outcome != .remote }
        for event in entries.filter({ $0.outcome == .remote }) + observations where event.rule.project == project {
            if result.contains(where: { prior in
                prior.rule.id == event.rule.id && abs(prior.at.timeIntervalSince(event.at)) <= 0.001 &&
                [.accepted, .remote, .writebackFailed].contains(prior.outcome)
            }) { continue }
            result.append(event)
        }
        return Array(result.sorted { $0.at > $1.at }.prefix(500))
    }
}

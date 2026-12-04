import SwiftUI

extension MonitorRule {
    var inLocalLedger: Bool { project == AlertConnection.local.project }
}

private extension AlertEvent {
    var resultLabel: String {
        if rule.inLocalLedger && outcome == .remote { return "账本已触发 · 送达未知" }
        return outcome.title
    }

    var resultSymbol: String {
        if outcome.isProblem { return "exclamationmark.triangle" }
        if outcome == .remote { return rule.inLocalLedger ? "internaldrive" : "icloud" }
        return "checkmark.circle"
    }
}

extension AlertOutcome {
    var isProblem: Bool {
        switch self {
        case .failed, .denied, .writebackFailed: return true
        case .remote, .accepted: return false
        }
    }

    fileprivate var tint: Color {
        isProblem ? .orange : (self == .remote ? .secondary : BoardStyle.emerald)
    }
}

private func timestamp(_ date: Date) -> String {
    date.formatted(.dateTime.locale(Locale(identifier: "zh_CN")).year().month(.twoDigits).day(.twoDigits)
        .hour(.twoDigits(amPM: .omitted)).minute(.twoDigits).second(.twoDigits))
}

private func amount(_ price: Decimal) -> String {
    BoardStyle.number(price, minDigits: 0, maxDigits: 8)
}

struct AlertRuleRow: View {
    @EnvironmentObject private var monitor: MonitorController
    let rule: MonitorRule
    let name: String?
    let latest: AlertEvent?
    let checkingShared: Bool
    let locked: Bool
    let showHistory: () -> Void
    let toggle: (Bool) -> Void
    let remove: () -> Void

    private var shared: Bool { rule.project != nil }
    private var readOnly: Bool { rule.kind == .unsupported || rule.asset.assetType == "Unknown" }
    private var completed: Bool {
        guard !rule.kind.isWindowed, !readOnly else { return false }
        return shared ? !rule.enabled && rule.remoteLastTriggered != nil : monitor.alreadyFired(rule)
    }

    private func status(_ date: Date) -> (String, Color) {
        if readOnly { return (rule.enabled ? "已启用 · 仅查看" : "已暂停 · 仅查看", .secondary) }
        if completed { return ("已完成", BoardStyle.emerald) }
        if !rule.enabled { return ("已暂停", .secondary) }
        if shared && !rule.kind.isWindowed && checkingShared && latest?.outcome == .writebackFailed &&
            monitor.status.lastTriggered[rule.id] != nil {
            return ("本机已提醒 · 待核对", .orange)
        }
        if !rule.isUsable { return ("Mac 暂不支持", .orange) }
        if rule.kind.isWindowed, let last = [monitor.status.lastTriggered[rule.id], rule.remoteLastTriggered]
            .compactMap({ $0 }).max() {
            let end = last.addingTimeInterval(TimeInterval(rule.cooldownMinutes) * 60)
            if end > date { return ("冷却至 " + BoardStyle.time(end), .secondary) }
        }
        if shared && !checkingShared {
            return rule.inLocalLedger ? ("已启用 · 未检查", .secondary) : ("共享已启用", .blue)
        }
        if !monitor.settings.enabled { return ("已启用 · 后台关闭", .secondary) }
        if !monitor.running { return ("助手未运行", .orange) }
        if monitor.status.notificationsAllowed == false { return ("通知未授权", .orange) }
        if shared && monitor.status.sharedError != nil {
            return (rule.inLocalLedger ? "本地账本读写异常" : "共享同步异常", .orange)
        }
        if let sample = monitor.status.quotes[rule.asset.id] {
            if !MarketQuotes.isFresh(sample, now: date) { return ("报价已过期", .orange) }
            if rule.kind.isWindowed {
                let earliest = monitor.status.samples[rule.asset.id]?.first?.date ?? date
                let interval = TimeInterval(rule.windowMinutes * 60)
                if sample.date.timeIntervalSince(earliest) < interval * 0.75 { return ("积累样本中", .secondary) }
            }
            return ("监控中", BoardStyle.emerald)
        }
        return ("等待报价", .secondary)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 10) {
                Text(rule.asset.symbol).font(.headline).lineLimit(1).help(rule.asset.symbol)
                if let name, name != rule.asset.symbol {
                    Text(name).lineLimit(1).foregroundStyle(.secondary).help(name)
                }
                Spacer(minLength: 8)
                TimelineView(.periodic(from: .now, by: 60)) { context in
                    let value = status(context.date)
                    Text(value.0).font(.caption.weight(.medium)).foregroundStyle(value.1)
                        .padding(.vertical, 4).padding(.horizontal, 8)
                        .background(value.1.opacity(0.1), in: Capsule())
                }.fixedSize()
                Button("历史", action: showHistory).buttonStyle(.link)
                    .accessibilityLabel("查看 \(rule.asset.symbol) 的触发历史")
                if !readOnly {
                    Group {
                        if completed {
                            Button("重新启用") { toggle(true) }
                        } else {
                            Toggle("启用 \(rule.asset.symbol)", isOn: Binding(get: { rule.enabled }, set: toggle))
                                .toggleStyle(.switch).labelsHidden().controlSize(.small)
                        }
                        Button(role: .destructive, action: remove) { Image(systemName: "trash") }
                            .buttonStyle(.borderless).accessibilityLabel("移除 \(rule.asset.symbol) 提醒")
                    }.disabled(locked)
                }
            }
            Text(rule.conditionText + (rule.kind.isWindowed ? " · 冷却 \(rule.cooldownMinutes) 分钟" :
                    (rule.kind == .unsupported ? "" : " · 一次性")))
                .fixedSize(horizontal: false, vertical: true)
            if let latest {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Text("最近触发 " + timestamp(latest.at)).monospacedDigit()
                    Text(latest.resultLabel).foregroundStyle(latest.outcome.tint)
                }.font(.callout)
            } else if let stamp = rule.remoteLastTriggered {
                Text("最近触发 " + timestamp(stamp) + " · 送达未知").font(.callout).foregroundStyle(.secondary)
            } else {
                Text("尚无触发记录").font(.callout).foregroundStyle(.secondary)
            }
            if let quote = monitor.status.quotes[rule.asset.id], !shared || checkingShared {
                Text("上次报价 \(amount(quote.price)) \(rule.asset.currency) · \(BoardStyle.time(quote.date)) · \(quote.source)")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }.padding(.vertical, 3)
    }
}

struct AlertHistoryRow: View {
    @EnvironmentObject private var store: BoardStore
    let event: AlertEvent
    private var rule: MonitorRule { event.rule }
    private var sourceLabel: String {
        if rule.project == nil { return store.isLocal ? "独立规则" : "本机" }
        return rule.inLocalLedger ? "本地账本" : "共享"
    }
    private var missingQuote: String {
        guard event.outcome == .remote else { return "旧版记录未保存触发时的报价。" }
        return rule.inLocalLedger
            ? "本地账本只记录了触发时间，未保存当时报价和通知结果。条件按读取时的规则显示。"
            : "共享表未保留触发价和通知结果，条件按同步时的规则显示。"
    }
    private var problemNote: String {
        if event.outcome == .writebackFailed {
            return rule.inLocalLedger ? "系统已受理通知，请刷新本地规则核对保存结果。" : "系统已受理通知，请同步共享规则核对回写结果。"
        }
        return event.outcome == .denied ? "请在系统设置中允许提醒助手发送通知。" : "本次未提交成功，条件仍满足时助手会重试。"
    }

    private func change(_ quote: MarketQuote, _ baseline: MarketQuote) -> String {
        let delta = quote.price - baseline.price
        let prefix = delta > 0 ? "+" : ""
        if rule.kind.isPercentage && baseline.price > 0 {
            return prefix + amount(delta * 100 / baseline.price) + "%"
        }
        return prefix + amount(delta) + " " + rule.asset.currency
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack(spacing: 9) {
                Text(rule.asset.symbol).font(.headline)
                Text(sourceLabel).font(.caption).foregroundStyle(.secondary)
                Text(timestamp(event.at)).monospacedDigit().foregroundStyle(.secondary)
                Spacer()
                Label(event.resultLabel, systemImage: event.resultSymbol)
                    .font(.callout.weight(.medium)).foregroundStyle(event.outcome.tint)
            }
            Text(rule.conditionText)
            if let quote = event.quote {
                HStack(spacing: 9) {
                    if let baseline = event.baseline {
                        Text("基准价 " + amount(baseline.price)).help(timestamp(baseline.date))
                        Image(systemName: "arrow.right")
                        Text("触发价 " + amount(quote.price) + " " + rule.asset.currency)
                        Text(change(quote, baseline)).fontWeight(.medium)
                    } else {
                        Text("触发价 " + amount(quote.price) + " " + rule.asset.currency)
                    }
                }.monospacedDigit()
                Text("行情时间 " + timestamp(quote.date) + " · " + quote.source)
                    .font(.caption).foregroundStyle(.secondary)
            } else {
                Text(missingQuote)
                    .font(.caption).foregroundStyle(.secondary)
            }
            if event.outcome.isProblem {
                Text(problemNote)
                    .font(.callout).foregroundStyle(.orange)
            }
        }
        .textSelection(.enabled)
        .padding(15).frame(maxWidth: .infinity, alignment: .leading)
        .background(.background, in: RoundedRectangle(cornerRadius: 12))
    }
}

import SwiftUI
import Charts

private enum HistoryMetric: String, CaseIterable {
    case marketValue = "持仓市值", performance = "累计收益率"

    func number(_ point: ChartPoint) -> Double {
        switch self {
        case .marketValue: NSDecimalNumber(decimal: point.valueCNY).doubleValue
        case .performance: point.returnPct
        }
    }

    func label(_ point: ChartPoint) -> String {
        switch self {
        case .marketValue: "¥" + BoardStyle.number(point.valueCNY)
        case .performance: BoardStyle.percent(point.returnPct / 100, signed: true)
        }
    }
}

struct HistoryPanel: View {
    @EnvironmentObject private var store: BoardStore
    let snapshot: PortfolioSnapshot
    var compact = false
    @State private var range: HistoryRange = .quarter
    @State private var metric: HistoryMetric = .marketValue

    var body: some View {
        let estimates = store.historyPreferences.estimatesEnabled
        let history = estimates ? snapshot.estimatedPerformance ?? snapshot.performance : snapshot.performance
        let window = HistoryWindow(points: history, range: range, firstTrade: snapshot.historyStart,
                                   end: snapshot.historyEnd)
        BoardPanel {
            HStack {
                Picker("走势指标", selection: $metric) {
                    ForEach(HistoryMetric.allCases, id: \.self) { item in Text(item.rawValue).tag(item) }
                }.labelsHidden().pickerStyle(.segmented).frame(width: 180)
                Spacer()
                Picker("历史区间", selection: $range) {
                    ForEach(HistoryRange.allCases, id: \.self) { item in Text(item.rawValue).tag(item) }
                }.labelsHidden().pickerStyle(.segmented).frame(width: 318)
            }
            HStack {
                Toggle("缺价按成本估算", isOn: store.chartEstimateBinding)
                    .toggleStyle(.switch).controlSize(.small)
                    .help("仅用于历史图。没有可沿用的价格时，用当日剩余持仓成本估算。缺汇率或成本时保留断点。")
                Spacer()
                if !window.estimatedPeriods.isEmpty {
                    Label("橙色区域含成本估算", systemImage: "square.fill").foregroundStyle(.orange)
                } else if metric == .performance, estimates,
                          let first = window.points.first,
                          history.contains(where: { $0.segment == first.segment && $0.estimated && $0.date < first.date }) {
                    Text("累计收益含区间前的成本估算").foregroundStyle(.secondary)
                }
            }.font(.callout)
            if let start = window.start, let end = window.end, start < end, !window.points.isEmpty {
                if !compact { metrics(window) }
                HistoryPlot(window: window, domain: start...end, metric: metric, compact: compact)
                    .id(PlotKey(range: range, estimates: estimates))
                if window.opening == nil || window.closing == nil ||
                    window.opening?.segment != window.closing?.segment {
                    Label("部分日期无法估值，曲线在缺口处断开。各段收益率单独起算，跨段区间收益率留空。",
                          systemImage: "info.circle")
                        .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    if store.isLocal { priceButton }
                }
            } else {
                VStack(spacing: 10) {
                    Label("可用历史数据不足", systemImage: "chart.xyaxis.line").font(.headline)
                    Text(history.count < 2 ? "请检查历史价格与汇率，或打开成本估算。" : "所选区间缺少估值，请尝试更长的时间范围。")
                        .foregroundStyle(.secondary)
                    if store.isLocal { priceButton }
                }.frame(maxWidth: .infinity, minHeight: 155)
            }
        }
        .environment(\.timeZone, .gmt)
    }

    private struct PlotKey: Hashable {
        let range: HistoryRange
        let estimates: Bool
    }

    private var priceButton: some View {
        Button(store.historyRunning ? "查看补齐进度" : "检查历史行情与手工价格") {
            store.showHistory = UUID()
        }
    }

    private func metrics(_ window: HistoryWindow) -> some View {
        HStack(alignment: .lastTextBaseline, spacing: 32) {
            BoardMetric(title: window.opening?.estimated == true ? "期初市值 · 估算" : "期初市值 · CNY",
                        value: BoardStyle.number(window.opening?.valueCNY))
            BoardMetric(title: window.closing?.estimated == true ? "期末市值 · 估算" : "期末市值 · CNY",
                        value: BoardStyle.number(window.closing?.valueCNY))
            let interval = window.intervalReturn
            BoardMetric(title: window.estimatedPeriods.isEmpty ? "区间收益率" : "区间收益率 · 含估算",
                        value: interval.map { BoardStyle.percent($0, signed: true) } ?? "—",
                        color: BoardStyle.tone(interval.map { Decimal($0) }))
        }
    }
}

/// Selection changes only the plot. Range filtering and sampling stay in the parent.
private struct HistoryPlot: View {
    let window: HistoryWindow
    let domain: ClosedRange<Date>
    let metric: HistoryMetric
    let compact: Bool
    @State private var selection: Date?

    var body: some View {
        let selected = window.nearest(to: selection)
        let point = selection == nil ? window.points.last : selected
        HStack(alignment: .firstTextBaseline) {
            if let point {
                Text(BoardStyle.date(point.date))
                Text(metric.label(point)).fontWeight(.semibold).foregroundStyle(.primary)
                if point.estimated { Text("含成本估算").foregroundStyle(.orange) }
            } else if let selection {
                Text(BoardStyle.date(selection))
                Text("该时段缺少完整估值")
            }
            Spacer()
            Text(metric == .performance ? "估算时间加权收益 · 按当前汇率" : "历史日值 · 人民币")
        }
        .font(.callout).foregroundStyle(.secondary).monospacedDigit()
        graph(selected).frame(height: compact ? 164 : 280)
        HStack {
            Text("\(BoardStyle.date(domain.lowerBound)) – \(BoardStyle.date(domain.upperBound))")
            Spacer()
            Text("\(window.points.count) 个估值日 · 绘制 \(window.sampled.count) 点")
        }.font(.caption).foregroundStyle(.secondary)
    }

    private func graph(_ selected: ChartPoint?) -> some View {
        let values = window.points.map { metric.number($0) }
        let low = values.min() ?? 0
        let high = values.max() ?? 0
        let padding = max((high - low) * 0.13, abs(high) * 0.0005, 0.01)
        let floor = low - padding
        let trend = BoardStyle.emerald
        let longSpan = domain.upperBound.timeIntervalSince(domain.lowerBound) > 365 * 86_400
        let gradient = LinearGradient(colors: [trend.opacity(0.23), trend.opacity(0.01)],
                                      startPoint: .top, endPoint: .bottom)
        let counts = Dictionary(grouping: window.sampled, by: \.segment).mapValues(\.count)
        return Chart {
            ForEach(window.estimatedPeriods, id: \.lowerBound) { period in
                if period.lowerBound == period.upperBound {
                    RuleMark(x: .value("成本估算日", period.lowerBound))
                        .lineStyle(StrokeStyle(lineWidth: 3)).foregroundStyle(.orange.opacity(0.5))
                } else {
                    RectangleMark(xStart: .value("估算开始", period.lowerBound),
                                  xEnd: .value("估算结束", period.upperBound))
                        .foregroundStyle(.orange.opacity(0.15))
                }
            }
            ForEach(window.sampled) { point in
                if counts[point.segment] == 1 {
                    PointMark(x: .value("日期", point.date), y: .value(metric.rawValue, metric.number(point)))
                        .foregroundStyle(trend)
                } else {
                    AreaMark(x: .value("日期", point.date), yStart: .value("下界", floor),
                             yEnd: .value(metric.rawValue, metric.number(point)),
                             series: .value("连续估值段", point.segment))
                        .foregroundStyle(gradient)
                        .accessibilityHidden(true)
                    LineMark(x: .value("日期", point.date), y: .value(metric.rawValue, metric.number(point)),
                             series: .value("连续估值段", point.segment))
                        .foregroundStyle(trend)
                        .lineStyle(StrokeStyle(lineWidth: 2, lineJoin: .round))
                        .accessibilityValue(metric.label(point) + (point.estimated ? "，含成本估算" : ""))
                }
            }
            if let selected {
                RuleMark(x: .value("查看日期", selected.date))
                    .foregroundStyle(.secondary.opacity(0.45))
                    .lineStyle(StrokeStyle(dash: [4, 4]))
                PointMark(x: .value("查看日期", selected.date), y: .value(metric.rawValue, metric.number(selected)))
                    .foregroundStyle(selected.estimated ? Color.orange : trend)
            }
        }
        .chartXScale(domain: domain)
        .chartYScale(domain: floor...(high + padding))
        .chartYAxis {
            AxisMarks(position: .trailing, values: .automatic(desiredCount: 4)) { axis in
                AxisGridLine(stroke: StrokeStyle(lineWidth: 0.5, dash: [3, 3]))
                if let number = axis.as(Double.self) {
                    AxisValueLabel {
                        if metric == .performance {
                            Text(BoardStyle.percent(number / 100))
                        } else {
                            Text(number.formatted(.number.precision(.fractionLength(0...2))))
                        }
                    }
                }
            }
        }
        .chartXAxis {
            AxisMarks(values: window.ticks) { axis in
                if let day = axis.as(Date.self) {
                    AxisValueLabel {
                        Text(BoardStyle.date(day, year: longSpan, monthOnly: longSpan))
                    }
                }
            }
        }
        .chartXSelection(value: $selection)
    }
}

struct PerformanceView: View {
    let snapshot: PortfolioSnapshot
    let inspect: (WarningTarget) -> Void

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                SnapshotWarnings(snapshot: snapshot, inspect: inspect)
                HistoryPanel(snapshot: snapshot)
                Text("历史市值按当前参考汇率折算。区间收益率使用完整日值计算。缺价时只在图中使用当日剩余成本估算，不会写入历史行情。")
                    .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                RealizedDetails(totals: snapshot.overview, inspect: inspect)
            }.padding(22)
        }
    }
}

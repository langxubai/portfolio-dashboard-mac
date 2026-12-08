import SwiftUI
import Charts

private enum HistoryRange: String, CaseIterable {
    case month = "1 个月", quarter = "3 个月", year = "1 年", all = "全部"

    func points(in history: [ChartPoint]) -> [ChartPoint] {
        guard self != .all, let last = history.last else { return history }
        let months = self == .month ? 1 : self == .quarter ? 3 : 12
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .gmt
        guard let start = calendar.date(byAdding: .month, value: -months, to: last.date) else { return history }
        return Array(history.drop { $0.date < start })
    }
}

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
    let points: [ChartPoint]
    var compact = false
    @State private var range: HistoryRange = .quarter
    @State private var metric: HistoryMetric = .marketValue
    @State private var selection: Date?

    var body: some View {
        let window = range.points(in: points)
        BoardPanel {
            HStack {
                Picker("走势指标", selection: $metric) {
                    ForEach(HistoryMetric.allCases, id: \.self) { item in
                        Text(item.rawValue).tag(item)
                    }
                }
                .labelsHidden().pickerStyle(.segmented).frame(width: 172)
                Spacer()
                Picker("历史区间", selection: $range) {
                    ForEach(HistoryRange.allCases, id: \.self) { item in
                        Text(item.rawValue).tag(item)
                    }
                }
                .labelsHidden().pickerStyle(.segmented).frame(width: 245)
            }
            if let first = window.first, let last = window.last, window.count > 1 {
                if !compact {
                    HStack(alignment: .lastTextBaseline, spacing: 32) {
                        BoardMetric(title: "期初市值 · CNY", value: BoardStyle.number(first.valueCNY))
                        BoardMetric(title: "期末市值 · CNY", value: BoardStyle.number(last.valueCNY))
                        let interval = intervalReturn(first, last)
                        BoardMetric(title: "区间收益率", value: interval.map { BoardStyle.percent($0, signed: true) } ?? "—",
                                    color: BoardStyle.tone(interval.map { Decimal($0) }))
                    }
                }
                let selected = nearest(to: selection, in: window)
                HStack(alignment: .firstTextBaseline) {
                    let point = selected ?? last
                    Text(BoardStyle.date(point.date))
                    Text(metric.label(point)).fontWeight(.semibold).foregroundStyle(.primary)
                    Spacer()
                    Text(metric == .performance ? "估算时间加权收益 · 按当前汇率" : "历史日值 · 人民币")
                }
                .font(.callout).foregroundStyle(.secondary).monospacedDigit()
                graph(window, selected)
                    .frame(height: compact ? 164 : 280)
                HStack {
                    Text("\(BoardStyle.date(first.date)) – \(BoardStyle.date(last.date))")
                    Spacer()
                    Text("历史数据截至末个可估值日")
                }
                .font(.caption).foregroundStyle(.secondary)
            } else {
                VStack(spacing: 10) {
                    Label("可用历史数据不足", systemImage: "chart.xyaxis.line").font(.headline)
                    Text(points.count < 2 ? "至少需要两天完整的历史估值。" : "请选择更长的时间范围。")
                        .foregroundStyle(.secondary)
                    if store.isLocal && points.count < 2 {
                        Button(store.historyRunning ? "查看补齐进度" : "检查历史行情与手工价格") {
                            store.showHistory = UUID()
                        }
                    }
                }.frame(maxWidth: .infinity, minHeight: 155)
            }
        }
        .onChange(of: range) { selection = nil }
        .environment(\.timeZone, .gmt)
    }

    private func intervalReturn(_ first: ChartPoint, _ last: ChartPoint) -> Double? {
        guard first.returnPct > -100 else { return nil }
        return (100 + last.returnPct) / (100 + first.returnPct) - 1
    }

    private func nearest(to date: Date?, in window: [ChartPoint]) -> ChartPoint? {
        guard let date else { return nil }
        return window.min { abs($0.date.timeIntervalSince(date)) < abs($1.date.timeIntervalSince(date)) }
    }

    private func graph(_ window: [ChartPoint], _ selected: ChartPoint?) -> some View {
        let values = window.map { metric.number($0) }
        let low = values.min() ?? 0
        let high = values.max() ?? 0
        let padding = max((high - low) * 0.13, abs(high) * 0.0005, 0.01)
        let floor = low - padding
        let trend = BoardStyle.emerald
        let spanDays = window[window.endIndex - 1].date.timeIntervalSince(window[0].date) / 86_400
        let ticks = stride(from: 0, to: window.count, by: max(1, (window.count + 5) / 6))
            .map { window[$0].date }
        let gradient = LinearGradient(colors: [trend.opacity(0.23), trend.opacity(0.01)],
                                      startPoint: .top, endPoint: .bottom)
        return Chart {
            ForEach(window) { point in
                AreaMark(x: .value("日期", point.date), yStart: .value("下界", floor),
                         yEnd: .value(metric.rawValue, metric.number(point)))
                    .foregroundStyle(gradient)
                    .accessibilityHidden(true)
                LineMark(x: .value("日期", point.date), y: .value(metric.rawValue, metric.number(point)))
                    .foregroundStyle(trend)
                    .lineStyle(StrokeStyle(lineWidth: 2, lineJoin: .round))
                    .accessibilityValue(metric.label(point))
            }
            if let selected {
                RuleMark(x: .value("查看日期", selected.date))
                    .foregroundStyle(.secondary.opacity(0.45))
                    .lineStyle(StrokeStyle(dash: [4, 4]))
                PointMark(x: .value("查看日期", selected.date), y: .value(metric.rawValue, metric.number(selected)))
                    .foregroundStyle(trend)
            }
        }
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
            AxisMarks(values: ticks) { axis in
                if let day = axis.as(Date.self) {
                    AxisValueLabel {
                        Text(BoardStyle.date(day, year: spanDays > 365, monthOnly: spanDays > 365))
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
                HistoryPanel(points: snapshot.performance)
                Text("历史市值按当前汇率折算成人民币。区间收益率根据所选首尾两天的累计收益率复合计算，累计曲线以最早可估值日为起点。")
                    .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }.padding(22)
        }
    }
}

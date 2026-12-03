import SwiftUI

enum BoardStyle {
    static let emerald = Color(nsColor: NSColor(name: nil) { appearance in
        appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            ? NSColor(srgbRed: 0.23, green: 0.82, blue: 0.66, alpha: 1)
            : NSColor(srgbRed: 0.01, green: 0.48, blue: 0.38, alpha: 1)
    })
    static let palette: [Color] = [
        emerald, .indigo, .orange, .cyan, .purple, .brown, .pink, .gray
    ]

    static func tone(_ amount: Decimal?) -> Color {
        guard let amount, amount != 0 else { return .primary }
        return amount > 0 ? emerald : .red
    }

    static func assetName(_ type: String) -> String {
        switch type.lowercased() {
        case "stock": "股票"
        case "etf": "ETF"
        case "fund": "基金"
        case "fundcn": "场外基金"
        case "crypto": "加密资产"
        case "forex": "外汇"
        case "custom": "自定义资产"
        default: type
        }
    }

    static func number(_ value: Decimal?, minDigits: Int = 2, maxDigits: Int = 2) -> String {
        guard let value else { return "—" }
        return value.formatted(.number.locale(Locale(identifier: "zh_CN"))
            .precision(.fractionLength(minDigits...maxDigits)))
    }

    static func signed(_ value: Decimal?) -> String {
        guard let value else { return "—" }
        let sign = value > 0 ? "+" : ""
        return sign + number(value)
    }

    static func percent(_ fraction: Double, signed: Bool = false) -> String {
        let sign = signed && fraction > 0 ? "+" : ""
        return sign + fraction.formatted(.percent.precision(.fractionLength(signed ? 2 : 1)))
    }

    static func date(_ value: Date, year: Bool = true, monthOnly: Bool = false) -> String {
        // Historical dates are UTC day identifiers. A change of local time zone
        // must not move the same close to the previous calendar day.
        var style = Date.FormatStyle().month(.twoDigits).locale(Locale(identifier: "zh_CN"))
        style.timeZone = .gmt
        if year { style = style.year() }
        if !monthOnly { style = style.day(.twoDigits) }
        return value.formatted(style)
    }

    static func time(_ value: Date) -> String {
        value.formatted(.dateTime.locale(Locale(identifier: "zh_CN"))
            .year().month(.twoDigits).day(.twoDigits).hour(.twoDigits(amPM: .omitted)).minute(.twoDigits))
    }
}

struct BoardPanel<Content: View>: View {
    @ViewBuilder let content: () -> Content

    var body: some View {
        VStack(alignment: .leading, spacing: 16, content: content)
            .frame(maxWidth: .infinity, alignment: .topLeading)
            .padding(20)
            .background(.background, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .strokeBorder(.quaternary, lineWidth: 1)
            }
    }
}

struct BoardSearch: View {
    @Binding var query: String

    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
            TextField("搜索名称或代码", text: $query)
                .textFieldStyle(.plain)
            if !query.isEmpty {
                Button { query = "" } label: {
                    Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("清除搜索")
            }
        }
        .padding(.horizontal, 9)
        .padding(.vertical, 6)
        .background(.quaternary.opacity(0.55), in: RoundedRectangle(cornerRadius: 8))
        .frame(minWidth: 135, idealWidth: 215, maxWidth: 260)
    }
}

struct SnapshotWarnings: View {
    let snapshot: PortfolioSnapshot
    @State private var expanded = false

    var body: some View {
        if let first = snapshot.warnings.first {
            DisclosureGroup(isExpanded: $expanded) {
                VStack(alignment: .leading, spacing: 6) {
                    ForEach(snapshot.warnings.indices, id: \.self) { index in
                        Text(snapshot.warnings[index]).textSelection(.enabled)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.top, 6)
            } label: {
                Label {
                    Text("账本同步时的提示 · " + first).lineLimit(1)
                } icon: {
                    Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                }
            }
            .font(.callout)
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            .background(.orange.opacity(0.09), in: RoundedRectangle(cornerRadius: 10))
        }
    }
}

struct BoardMetric: View {
    let title: String
    let value: String
    var color: Color = .primary
    var prominent = false

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title).foregroundStyle(.secondary).font(.callout)
            Text(value)
                .font(.system(size: prominent ? 33 : 23, weight: .semibold, design: .rounded))
                .monospacedDigit()
                .lineLimit(1)
                .minimumScaleFactor(0.68)
                .foregroundStyle(color)
                .textSelection(.enabled)
        }
        .accessibilityElement(children: .combine)
    }
}

import SwiftUI

struct WarningTarget {
    let page: Page
    let symbol: String
    let accountID: String?
}

struct SnapshotWarnings: View {
    let snapshot: PortfolioSnapshot
    let inspect: (WarningTarget) -> Void
    @EnvironmentObject private var store: BoardStore
    @State private var expanded = false
    @State private var showingAll = Set<LedgerWarning.Kind>()

    private struct Row {
        let issue: LedgerWarning
        let asset: LedgerAsset?
        let account: LedgerAccount?

        var subject: String {
            guard let asset else { return "未关联资产" }
            if asset.name.isEmpty || asset.name == asset.symbol { return asset.symbol }
            return asset.symbol + " · " + asset.name
        }

        func destination(local: Bool) -> WarningTarget? {
            guard let asset, !asset.symbol.isEmpty else { return nil }
            let page: Page
            switch issue.kind {
            case .missingLink: return nil
            case .oversold, .invalidTrade: page = .records
            case .cachedHistory: page = local ? .history : .records
            case .valuationGap: page = local && issue.hasPriceGap ? .history : .records
            case .missingPrice: page = local && asset.assetType == "Custom" ? .history : .holdings
            case .missingRate, .staleRate: page = .holdings
            }
            return WarningTarget(page: page, symbol: asset.symbol, accountID: account?.id)
        }
    }

    var body: some View {
        if let first = snapshot.warnings.first {
            let issues = snapshot.warningDetails ?? []
            let ids = Set(issues.compactMap(\.assetID))
            let assets = snapshot.assets.filter { ids.contains($0.id) }
            DisclosureGroup(isExpanded: $expanded) {
                if expanded {
                    if issues.isEmpty {
                        ForEach(snapshot.warnings.indices, id: \.self) { index in
                            Text(snapshot.warnings[index]).textSelection(.enabled)
                        }
                    } else {
                        details(issues, assets: assets)
                    }
                }
            } label: {
                Label {
                    Text("账本同步时的提示 · " + summary(assets, issues: issues, first: first))
                        .lineLimit(1).truncationMode(.tail)
                } icon: {
                    Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                }
            }
            .font(.callout)
            .padding(.horizontal, 14).padding(.vertical, 10)
            .background(.orange.opacity(0.09), in: RoundedRectangle(cornerRadius: 10))
        }
    }

    private func summary(_ assets: [LedgerAsset], issues: [LedgerWarning], first: String) -> String {
        guard !assets.isEmpty else { return first }
        let priority = Set(issues.filter { $0.kind.title == first }.compactMap(\.assetID))
        let ordered = assets.filter { priority.contains($0.id) } + assets.filter { !priority.contains($0.id) }
        let symbols = ordered.prefix(3).map(\.symbol).joined(separator: "、")
        let suffix = assets.count > 3 ? " 等 \(assets.count) 项资产" : ""
        let title = snapshot.warnings.count == 1 ? first : "\(first)等 \(snapshot.warnings.count) 类问题"
        return title + " · " + symbols + suffix
    }

    private func details(_ issues: [LedgerWarning], assets: [LedgerAsset]) -> some View {
        let catalogue = Dictionary(uniqueKeysWithValues: assets.map { ($0.id, $0) })
        let accounts = Dictionary(uniqueKeysWithValues: snapshot.accounts.map { ($0.id, $0) })
        let rows = issues.map { issue in
            Row(issue: issue, asset: issue.assetID.flatMap { catalogue[$0] },
                account: issue.accountID.flatMap { accounts[$0] })
        }.sorted { ($0.subject, $0.account?.name ?? "", $0.issue.detail) < ($1.subject, $1.account?.name ?? "", $1.issue.detail) }
        let groups = Dictionary(grouping: rows) { $0.issue.kind }
        return VStack(alignment: .leading, spacing: 10) {
            ForEach(LedgerWarning.Kind.allCases, id: \.self) { kind in
                if let group = groups[kind] {
                    Divider()
                    VStack(alignment: .leading, spacing: 4) {
                        Text("\(kind.title)（\(group.count)）").fontWeight(.semibold)
                        Text(kind.guidance).foregroundStyle(.secondary)
                    }
                    let limit = showingAll.contains(kind) ? group.count : min(group.count, 3)
                    ForEach(0..<limit, id: \.self) { index in warningRow(group[index]) }
                    if group.count > 3 {
                        Button(showingAll.contains(kind) ? "收起明细" : "查看其余 \(group.count - 3) 条") {
                            if !showingAll.insert(kind).inserted { showingAll.remove(kind) }
                        }.buttonStyle(.link)
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .fixedSize(horizontal: false, vertical: true)
        .padding(.top, 8)
    }

    private func warningRow(_ row: Row) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 12) {
            VStack(alignment: .leading, spacing: 3) {
                Text(row.subject).fontWeight(.medium)
                let owner = row.account.map { $0.name + "（" + $0.currency + "） · " } ?? ""
                Text(owner + row.issue.detail).foregroundStyle(.secondary).monospacedDigit()
            }
            .textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
            if let target = row.destination(local: store.isLocal) {
                Button { inspect(target) } label: {
                    Label(target.page.rawValue, systemImage: "arrow.right.circle")
                }
                .buttonStyle(.link).fixedSize()
                .accessibilityLabel("查看 \(row.subject) 的\(target.page.rawValue)")
            }
        }
    }
}

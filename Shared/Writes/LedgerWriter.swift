import Foundation

enum LedgerWriteIssue: LocalizedError, Equatable {
    case endpoint, invalidID, changed, denied, rejected, unknown, missingDeleteFunction, assetConflict

    var errorDescription: String? {
        switch self {
        case .endpoint: return "写入仅支持 Supabase 项目的 HTTPS 根地址（项目编号.supabase.co）。"
        case .invalidID: return "账户、资产或流水编号无效，请同步账本后重试。"
        case .changed: return "账本已变化或账户已有流水。请同步后核对记录。"
        case .assetConflict: return "资产代码或编号已存在，请刷新后从资产目录选择，避免重复添加。"
        case .denied: return "账本拒绝写入，请核对所选配置文件的写入权限。"
        case .rejected: return "账本未接受这次变更，请核对输入内容与关联记录。"
        case .unknown: return "暂时无法确认保存结果。请先同步并核对账本，避免重复录入。"
        case .missingDeleteFunction:
            return "数据库未启用安全删除。请先在对应项目执行 scripts/enable-empty-account-delete.sql。"
        }
    }
}

struct LedgerWriter {
    private let reader: LedgerReader

    init(config: DatabaseConfig, session: URLSession) throws {
        let url = config.baseURL
        guard let host = url.host?.lowercased(),
              host.range(of: #"^[a-z0-9-]+\.supabase\.co$"#, options: .regularExpression) != nil,
              url.port == nil || url.port == 443 else { throw LedgerWriteIssue.endpoint }
        reader = try LedgerReader(config: config, session: session)
    }

    static func apply(_ change: LedgerChange, config: DatabaseConfig) async throws {
        let settings = URLSessionConfiguration.ephemeral
        settings.urlCache = nil
        settings.httpCookieStorage = nil
        settings.urlCredentialStorage = nil
        settings.timeoutIntervalForResource = 45
        let session = URLSession(configuration: settings)
        defer { session.invalidateAndCancel() }
        try await LedgerWriter(config: config, session: session).apply(change)
    }

    /// Return false only when this exact request was already committed.
    private func needsWrite(_ change: LedgerChange) async throws -> Bool {
        if case .createAsset(let asset) = change {
            // A catalogue insert does not depend on positions or transaction history.
            let existing: [LedgerAsset] = try await reader.read("assets", fields: "id,symbol,name,asset_type,currency")
            if let saved = existing.first(where: { $0.id.caseInsensitiveCompare(asset.id) == .orderedSame }) {
                guard saved.symbol == asset.symbol, saved.name == asset.name,
                      saved.assetType == asset.assetType, saved.currency == asset.currency else {
                    throw LedgerWriteIssue.assetConflict
                }
                return false
            }
            try asset.validateCreation(existing: existing)
            return true
        }
        async let accounts: [LedgerData.Account] = reader.read("accounts", fields: "id,name,currency")
        async let assets: [LedgerData.Asset] = reader.read("assets", fields: "id,symbol,name,asset_type,currency")
        async let trades: [LedgerData.Trade] = reader.read(
            "transactions", fields: "id,account_id,asset_id,trade_type,trade_time,price,quantity",
            order: "trade_time.asc,created_at.asc,id.asc")
        let ledger = try await LedgerData(accounts: accounts, assets: assets, trades: trades,
                                          manual: [], quotes: [], rates: [])
        try Task.checkCancellation()
        // Recover an acknowledged-by-server write whose response was lost. Never
        // upsert: the same UUID with different contents must not overwrite a row.
        switch change {
        case .record(let trade):
            if let saved = ledger.trades.first(where: { $0.id == trade.id }) {
                guard saved.accountId == trade.accountID, saved.assetId == trade.assetID,
                      saved.tradeType == trade.tradeType, saved.quantity == trade.quantity,
                      saved.price == trade.price, abs(saved.tradeTime.timeIntervalSince(trade.tradeTime)) < 0.001
                else { throw LedgerWriteIssue.changed }
                return false
            }
        case .createAccount(let account):
            if let saved = ledger.accounts.first(where: { $0.id == account.id }) {
                guard saved.name == account.name, saved.currency == account.currency else {
                    throw LedgerWriteIssue.changed
                }
                return false
            }
        default: break
        }
        try change.validate(in: ledger.snapshot(at: Date()), precision: .shared)
        return true
    }

    func apply(_ change: LedgerChange) async throws {
        if case .updateTrade = change { throw LedgerWriteIssue.rejected }
        guard try await needsWrite(change) else { return }
        let request = try makeRequest(change)
        try Task.checkCancellation()
        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await reader.session.data(for: request, delegate: RedirectBlocker())
        } catch {
            // A lost connection can occur after COMMIT. Never retry automatically.
            throw LedgerWriteIssue.unknown
        }
        guard let http = response as? HTTPURLResponse else { throw LedgerWriteIssue.unknown }
        switch http.statusCode {
        case 200..<300: break
        case 401, 403: throw LedgerWriteIssue.denied
        case 404 where request.url?.path.contains("/rpc/") == true: throw LedgerWriteIssue.missingDeleteFunction
        case 409:
            if case .createAsset = change { throw LedgerWriteIssue.assetConflict }
            throw LedgerWriteIssue.changed
        case 408, 500...599: throw LedgerWriteIssue.unknown
        case 400..<500: throw LedgerWriteIssue.rejected
        default: throw LedgerWriteIssue.unknown
        }
        if case .deleteAccount = change {
            guard let deleted = try? JSONDecoder().decode(Bool.self, from: data) else {
                throw LedgerWriteIssue.unknown
            }
            guard deleted else { throw LedgerWriteIssue.changed }
        } else {
            struct Receipt: Decodable { let id: String }
            guard let rows = try? JSONDecoder().decode([Receipt].self, from: data) else {
                throw LedgerWriteIssue.unknown
            }
            if rows.isEmpty, case .updateAccount = change { throw LedgerWriteIssue.changed }
            guard rows.count == 1, rows[0].id.lowercased() == change.rowID.lowercased() else {
                throw LedgerWriteIssue.unknown
            }
        }
    }

    func makeRequest(_ change: LedgerChange) throws -> URLRequest {
        guard UUID(uuidString: change.rowID) != nil else { throw LedgerWriteIssue.invalidID }
        let encoder = JSONEncoder()
        let endpoint = reader.config.baseURL.appending(path: "rest/v1")
        var method = "POST"
        var url: URL
        let body: Data
        var query = [URLQueryItem(name: "select", value: "id")]
        switch change {
        case .createAsset(let asset):
            url = endpoint.appending(component: "assets")
            body = try encoder.encode(["id": asset.id, "symbol": asset.symbol, "name": asset.name,
                                       "asset_type": asset.assetType, "currency": asset.currency])
        case .createAccount(let account):
            url = endpoint.appending(component: "accounts")
            body = try encoder.encode(["id": account.id, "name": account.name, "currency": account.currency])
        case .updateAccount(let old, let new):
            guard old.id == new.id else { throw LedgerWriteIssue.invalidID }
            url = endpoint.appending(component: "accounts")
            method = "PATCH"
            query += [
                URLQueryItem(name: "id", value: "eq." + old.id),
                URLQueryItem(name: "name", value: "eq." + old.name),
                URLQueryItem(name: "currency", value: "eq." + old.currency)
            ]
            body = try encoder.encode(["name": new.name, "currency": new.currency])
        case .updateTrade:
            throw LedgerWriteIssue.rejected
        case .record(let trade):
            guard let kind = TradeKind(rawValue: trade.tradeType), !kind.localOnly, trade.price > 0 else {
                throw InvalidChange("共享账本仅支持单价大于零的买入、卖出和现金分红。")
            }
            guard UUID(uuidString: trade.accountID) != nil, UUID(uuidString: trade.assetID) != nil else {
                throw LedgerWriteIssue.invalidID
            }
            url = endpoint.appending(component: "transactions")
            struct Row: Encodable {
                let id, account_id, asset_id, trade_type, trade_time: String
                let quantity, price: Decimal
            }
            let date = trade.tradeTime.ISO8601Format(.init(includingFractionalSeconds: true))
            body = try encoder.encode(Row(id: trade.id, account_id: trade.accountID, asset_id: trade.assetID,
                                          trade_type: trade.tradeType, trade_time: date,
                                          quantity: trade.quantity, price: trade.price))
        case .deleteAccount(let account):
            // The legacy foreign key cascades deletion. A GET followed by a raw
            // DELETE would lose a transaction inserted between the two requests.
            url = endpoint.appending(path: "rpc/finance_board_delete_empty_account")
            query = []
            body = try encoder.encode(["p_id": account.id, "p_name": account.name, "p_currency": account.currency])
        }
        if !query.isEmpty {
            guard var components = URLComponents(url: url, resolvingAgainstBaseURL: false) else {
                throw LedgerIssue.invalidConfig
            }
            components.queryItems = query
            // PostgREST decodes '+' as a space in query strings.
            components.percentEncodedQuery = components.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B")
            guard let target = components.url else { throw LedgerIssue.invalidConfig }
            url = target
        }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 20)
        request.httpMethod = method
        request.httpBody = body
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue(reader.config.key, forHTTPHeaderField: "apikey")
        if !reader.config.key.hasPrefix("sb_") {
            request.setValue("Bearer \(reader.config.key)", forHTTPHeaderField: "Authorization")
        }
        if !query.isEmpty { request.setValue("return=representation", forHTTPHeaderField: "Prefer") }
        return request
    }
}

private extension LedgerChange {
    var rowID: String {
        switch self {
        case .createAsset(let asset): return asset.id
        case .record(let trade), .updateTrade(_, let trade): return trade.id
        case .createAccount(let account), .updateAccount(let account, _), .deleteAccount(let account):
            return account.id
        }
    }
}

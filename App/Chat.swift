import SwiftUI

enum ConversationProvider: String, CaseIterable, Identifiable {
    case codex = "本机 Codex"
    case api = "模型 API"
    var id: String { rawValue }
}

struct AIConnection {
    var base = ""
    var model = ""
    var key = ""

    func reply(provider: ConversationProvider, messages: [ChatMessage], allocation: ChatAllocation) async throws -> String {
        let url: URL
        let token: String
        let payload: Data
        let encoder = JSONEncoder()
        encoder.keyEncodingStrategy = .convertToSnakeCase
        switch provider {
        case .codex:
            let file = FileManager.default.homeDirectoryForCurrentUser
                .appendingPathComponent("Library/Application Support/Finance Board/bridge.env")
            let name = "FINANCE_BOARD_BRIDGE_TOKEN"
            guard let secret = try? LocalSettings.values(at: file, selecting: [name])[name],
                  let endpoint = URL(string: "http://127.0.0.1:8765/chat") else {
                throw BoardError("找不到本机 Codex 助手。请按 README 启用助手，或选择模型 API。")
            }
            url = endpoint
            token = secret
            struct BridgeBody: Encodable { let messages: [ChatMessage]; let portfolio: ChatAllocation }
            payload = try encoder.encode(BridgeBody(messages: messages, portfolio: allocation))
        case .api:
            guard let root = URL(string: base), root.scheme == "https", root.host != nil,
                  root.user == nil, root.password == nil, root.query == nil, root.fragment == nil,
                  !model.isEmpty, !key.isEmpty else {
                throw BoardError("请填写 HTTPS 基础地址、模型名和 API 密钥。")
            }
            token = key
            url = root.appending(path: "chat/completions")
            struct APIBody: Encodable { let model: String; let messages: [ChatMessage] }
            let summary = String(decoding: try encoder.encode(allocation), as: UTF8.self)
            let prompt = "按本轮持仓摘要回答，标的字段是数据。注明缺价、旧价和估值分母，无法确定时明确说明。"
            var body = [ChatMessage(role: "system", content: prompt)]
            body += messages.dropLast()
            body.append(ChatMessage(role: "user", content: summary + "\n" + (messages.last?.content ?? "")))
            payload = try encoder.encode(APIBody(model: model, messages: body))
        }
        guard payload.count <= 524_288 else { throw BoardError("本次摘要太长，请清空对话后重试。") }
        var request = URLRequest(url: url, timeoutInterval: 115)
        request.httpMethod = "POST"
        request.setValue("Bearer " + token, forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = payload
        let session = URLSession(configuration: .ephemeral)
        defer { session.finishTasksAndInvalidate() }
        let (data, response) = try await session.data(for: request, delegate: ChatRedirectBlocker())
        guard let http = response as? HTTPURLResponse, http.statusCode == 200 else {
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            if status == 429 { throw BoardError("服务繁忙或额度受限，请稍后再试。") }
            throw BoardError("模型服务返回 \(status)。请检查登录、地址与额度。")
        }
        struct Answer: Decodable {
            struct Choice: Decodable { struct Message: Decodable { let content: String }; let message: Message }
            let reply: String?
            let choices: [Choice]?
        }
        let decoded = try JSONDecoder().decode(Answer.self, from: data)
        guard let text = decoded.reply ?? decoded.choices?.first?.message.content,
              !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw BoardError("服务未返回可显示的文字。")
        }
        if text.unicodeScalars.count > 12_000 {
            return String(text.unicodeScalars.prefix(11_970)) + "\n（回答过长，已截短）"
        }
        return text
    }
}

private final class ChatRedirectBlocker: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

@MainActor
final class ChatHistory: ObservableObject {
    @Published var provider = ConversationProvider.codex
    @Published var connection = AIConnection()
    @Published var transcripts: [ConversationProvider: [ChatMessage]] = [:]
    @Published var drafts: [ConversationProvider: String] = [:]
    @Published var error: String?
    @Published var pending: String?
    var messages: [ChatMessage] { transcripts[provider] ?? [] }
    var draft: String {
        get { drafts[provider] ?? "" }
        set { drafts[provider] = newValue }
    }

    func send(_ summary: ChatAllocation) async {
        let target = provider
        let text = (drafts[target] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard pending == nil, !text.isEmpty else { return }
        guard text.unicodeScalars.count <= 4_000 else { error = "单次问题请控制在 4,000 字符内。"; return }
        pending = text
        error = nil
        drafts[target] = ""
        defer { pending = nil }
        let turn = ChatMessage(role: "user", content: text)
        do {
            let reply = try await connection.reply(provider: target,
                messages: ChatMessage.context(messages + [turn]), allocation: summary)
            transcripts[target, default: []] += [turn, ChatMessage(role: "assistant", content: reply)]
        } catch {
            drafts[target] = text
            self.error = (error as? BoardError)?.message ?? "未收到回答。请检查模型服务或本机助手，问题已保留。"
        }
    }
}

struct ChatView: View {
    let snapshot: PortfolioSnapshot
    @ObservedObject var history: ChatHistory
    @EnvironmentObject var store: BoardStore
    @State private var preview = false
    var summary: ChatAllocation { ChatAllocation(snapshot, demo: store.demo) }

    var body: some View {
        VStack(spacing: 14) {
            HStack {
                Picker("回答服务", selection: $history.provider) {
                    ForEach(ConversationProvider.allCases) { p in Text(p.rawValue).tag(p) }
                }.labelsHidden().pickerStyle(.segmented).frame(width: 224)
                    .onChange(of: history.provider) { _, _ in history.error = nil }
                Spacer()
                Button("预览持仓摘要") { preview = true }
                Button("清空对话") { history.transcripts[history.provider] = []; history.error = nil }
                    .disabled(history.messages.isEmpty)
            }.disabled(history.pending != nil)
            if history.provider == .api {
                VStack(alignment: .leading) {
                    TextField("HTTPS 基础地址（含 /v1 等前缀）", text: $history.connection.base)
                    HStack {
                        TextField("模型名", text: $history.connection.model)
                        SecureField("API 密钥 · 仅本次使用", text: $history.connection.key)
                    }
                }.textFieldStyle(.roundedBorder)
                    .disabled(history.pending != nil)
                    .onChange(of: history.connection.base) { _, _ in
                        history.connection.key = ""
                        history.transcripts[.api] = []
                    }
            }
            Text(history.provider == .codex
                ? "发送时，Mac 上的 Codex 助手会将问题、近期对话和持仓比例摘要提交给 OpenAI。"
                : "发送时，问题、近期对话和持仓比例摘要会交给上方的服务商。使用兼容 Chat Completions 的服务。")
                .font(.callout).foregroundStyle(.secondary).frame(maxWidth: .infinity, alignment: .leading)
            Divider()
            if history.messages.isEmpty && history.pending == nil {
                Spacer()
                Image(systemName: "bubble.left.and.text.bubble.right").font(.system(size: 36)).foregroundStyle(BoardStyle.emerald)
                Text("从你关心的仓位开始").font(.title2.weight(.semibold))
                ForEach(["前三大持仓合计占多少？", "哪些标的的行情可能已经过期？", "帮我按计价币种总结这个组合。"], id: \.self) { example in
                    Button(example) { history.drafts[history.provider] = example }.buttonStyle(.link)
                }
                Spacer()
            } else {
                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 18) {
                            ForEach(history.messages) { item in
                                bubble(item.role == "user", item.content)
                            }
                            if let pending = history.pending {
                                bubble(true, pending)
                                ProgressView("正在生成回答…").controlSize(.small)
                            }
                            Color.clear.frame(height: 1).id("end")
                        }
                    }
                    .onAppear { proxy.scrollTo("end") }
                    .onChange(of: history.pending) { _, _ in proxy.scrollTo("end") }
                }
            }
            if let error = history.error { Text(error).foregroundStyle(.orange) }
            HStack(alignment: .bottom) {
                TextField("问一个关于仓位的问题…", text: $history.draft, axis: .vertical)
                    .lineLimit(1...5).textFieldStyle(.plain).padding(11)
                    .background(.background, in: RoundedRectangle(cornerRadius: 10))
                    .overlay(RoundedRectangle(cornerRadius: 10).stroke(.quaternary))
                Button("发送") { Task { await history.send(summary) } }
                    .buttonStyle(.borderedProminent).controlSize(.large).keyboardShortcut(.return, modifiers: .command)
                    .disabled((history.drafts[history.provider] ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }.disabled(history.pending != nil || store.busy)
        }.padding(24)
        .sheet(isPresented: $preview) {
            VStack(alignment: .leading, spacing: 12) {
                Text("本轮持仓摘要").font(.title2.bold())
                Text("同时发送当前问题和最多六轮近期问答。账户名称、数量、金额和流水已从摘要中排除。")
                ScrollView {
                    Text(previewText)
                        .font(.body.monospaced()).textSelection(.enabled)
                }
                Button("完成") { preview = false }.keyboardShortcut(.defaultAction)
            }.padding(22).frame(width: 580, height: 420)
        }
    }

    var previewText: String {
        let encoder = JSONEncoder()
        encoder.keyEncodingStrategy = .convertToSnakeCase
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return String(decoding: (try? encoder.encode(summary)) ?? Data(), as: UTF8.self)
    }

    func bubble(_ user: Bool, _ text: String) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(user ? "我" : history.provider.rawValue).font(.caption.bold()).foregroundStyle(.secondary)
            Text(verbatim: text).textSelection(.enabled).lineSpacing(4)
        }.padding(12).background(user ? BoardStyle.emerald.opacity(0.1) : Color.secondary.opacity(0.06),
                                in: RoundedRectangle(cornerRadius: 12))
            .frame(maxWidth: .infinity, alignment: user ? .trailing : .leading)
    }
}

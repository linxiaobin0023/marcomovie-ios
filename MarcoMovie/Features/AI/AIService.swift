import Foundation

/// BYOK AI（OpenAI 兼容 chat/completions）。用户自填接口地址 / Key / 模型，
/// 未填 Key 或模型时零请求（所有入口直接隐藏或报错，不发任何网络请求）。
/// 兼容 OpenAI / DeepSeek / Moonshot / 通义 compatible-mode / Ollama 等
/// 任何实现 POST {base}/chat/completions + Bearer 的服务。
struct AIConfig: Equatable {
    var baseURL: String
    var apiKey: String
    var model: String

    var isReady: Bool {
        !apiKey.trimmingCharacters(in: .whitespaces).isEmpty
            && !model.trimmingCharacters(in: .whitespaces).isEmpty
            && AIService.endpointURL(baseURL: baseURL) != nil
    }

    static var current: AIConfig {
        let s = AppStore.shared.settings
        return AIConfig(baseURL: s.aiBaseURL, apiKey: s.aiAPIKey, model: s.aiModel)
    }
}

struct AIMessage: Equatable {
    var role: String // system / user / assistant
    var content: String
}

struct AIRecommendation: Identifiable, Equatable {
    var title: String
    var reason: String
    var id: String { title }
}

enum AIError: LocalizedError {
    case notConfigured
    case http(Int, String)
    case emptyReply
    case network(String)

    var errorDescription: String? {
        switch self {
        case .notConfigured:
            return "还没配置 AI：去「我的 → 设置 → AI 助手」填接口地址、Key 和模型。"
        case .http(let code, let body):
            return "AI 接口返回 \(code)\(body.isEmpty ? "" : "：\(body)")"
        case .emptyReply:
            return "AI 没有返回内容，换个说法再试。"
        case .network(let message):
            return "AI 请求失败：\(message)"
        }
    }
}

enum AIService {

    /// 冷启动判断是否显示 AI 入口：不触发 Keychain 解密，纯内存字段判断。
    static var isEnabled: Bool {
        let s = AppStore.shared.settings
        return !s.aiModel.trimmingCharacters(in: .whitespaces).isEmpty
            && s.hasAIAPIKey
            && endpointURL(baseURL: s.aiBaseURL) != nil
    }

    /// base 归一化：去尾斜杠；用户填了完整 /chat/completions 也不重复拼。
    static func endpointURL(baseURL: String) -> URL? {
        var base = baseURL.trimmingCharacters(in: .whitespacesAndNewlines)
        while base.hasSuffix("/") { base.removeLast() }
        guard !base.isEmpty else { return nil }
        if !base.hasSuffix("/chat/completions") {
            base += "/chat/completions"
        }
        guard let url = URL(string: base),
              let scheme = url.scheme, scheme == "https" || scheme == "http",
              url.host != nil else { return nil }
        return url
    }

    static func requestBody(model: String, messages: [AIMessage],
                            temperature: Double) -> [String: Any] {
        [
            "model": model,
            "messages": messages.map { ["role": $0.role, "content": $0.content] },
            "temperature": temperature,
            "stream": false,
        ]
    }

    /// 核心对话。无 Key/模型直接抛 notConfigured，绝不发请求。
    static func chat(messages: [AIMessage],
                     temperature: Double = 0.7,
                     config: AIConfig = .current) async throws -> String {
        let key = config.apiKey.trimmingCharacters(in: .whitespaces)
        let model = config.model.trimmingCharacters(in: .whitespaces)
        guard !key.isEmpty, !model.isEmpty,
              let url = endpointURL(baseURL: config.baseURL) else {
            throw AIError.notConfigured
        }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.timeoutInterval = 60
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        request.httpBody = try JSONSerialization.data(
            withJSONObject: requestBody(model: model, messages: messages,
                                        temperature: temperature))
        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await URLSession.shared.data(for: request)
        } catch {
            throw AIError.network(error.localizedDescription)
        }
        let status = (response as? HTTPURLResponse)?.statusCode ?? -1
        guard status == 200 else {
            throw AIError.http(status, errorSnippet(data))
        }
        guard let text = parseReply(data), !text.isEmpty else {
            throw AIError.emptyReply
        }
        return text
    }

    static func parseReply(_ data: Data) -> String? {
        struct Reply: Decodable {
            struct Choice: Decodable {
                struct Message: Decodable { var content: String? }
                var message: Message?
                var text: String?
            }
            var choices: [Choice]?
        }
        guard let reply = try? JSONDecoder().decode(Reply.self, from: data),
              let choice = reply.choices?.first else { return nil }
        let text = (choice.message?.content ?? choice.text ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return text.isEmpty ? nil : text
    }

    private static func errorSnippet(_ data: Data) -> String {
        struct Err: Decodable {
            struct Inner: Decodable { var message: String? }
            var error: Inner?
            var message: String?
        }
        if let err = try? JSONDecoder().decode(Err.self, from: data),
           let message = err.error?.message ?? err.message, !message.isEmpty {
            return String(message.prefix(160))
        }
        return String(String(data: data, encoding: .utf8)?.prefix(160) ?? "")
    }

    /// 设置页「测试连接」：一句 ping，成功回模型原话（截断）。
    static func testConnection(config: AIConfig) async throws -> String {
        let reply = try await chat(
            messages: [AIMessage(role: "user", content: "只回复两个字：在的")],
            temperature: 0, config: config)
        return String(reply.prefix(40))
    }

    // MARK: - 搜索理解

    /// 自然语言 → 可直接喂给源搜索的关键词（片名/演员/类型词）。
    static func interpretSearch(_ query: String) async throws -> [String] {
        let reply = try await chat(messages: [
            AIMessage(role: "system", content: """
                你是影视搜索助手。用户用自然语言描述想看的内容，你只输出一个 JSON 字符串数组，\
                给出 3-6 个最适合在影视源里搜索的关键词（优先具体片名，其次演员/导演名，\
                最后类型词）。不要解释，不要 markdown。
                """),
            AIMessage(role: "user", content: query),
        ], temperature: 0.3)
        return parseKeywords(reply)
    }

    static func parseKeywords(_ text: String) -> [String] {
        if let array = extractJSONArray(text),
           let data = array.data(using: .utf8),
           let list = try? JSONDecoder().decode([String].self, from: data) {
            return dedupe(list)
        }
        // 兜底：按行/顿号拆，去编号与引号。
        let parts = text.components(separatedBy: CharacterSet(charactersIn: "\n、,，;；"))
        return dedupe(parts.map { line in
            line.trimmingCharacters(in: CharacterSet(charactersIn: " \t-•*0123456789.、\"'《》"))
        })
    }

    // MARK: - AI 推荐

    /// 结合观看历史/收藏 + 用户当下心情，推荐具体片名（可点进搜索）。
    static func recommend(mood: String,
                          historyTitles: [String],
                          favoriteTitles: [String]) async throws -> [AIRecommendation] {
        var context = ""
        if !historyTitles.isEmpty {
            context += "最近看过：\(historyTitles.prefix(12).joined(separator: "、"))。\n"
        }
        if !favoriteTitles.isEmpty {
            context += "收藏了：\(favoriteTitles.prefix(12).joined(separator: "、"))。\n"
        }
        let want = mood.trimmingCharacters(in: .whitespacesAndNewlines)
        let reply = try await chat(messages: [
            AIMessage(role: "system", content: """
                你是懂用户的影视推荐助手。只输出一个 JSON 数组，每项是 \
                {"title":"片名","reason":"一句话理由，不超过30字"}，共 6 部。\
                片名用中文常用译名，不要推荐用户已经看过的，不要解释，不要 markdown。
                """),
            AIMessage(role: "user", content: context + (want.isEmpty
                ? "今晚想看点什么，你来挑。"
                : "我现在想看：\(want)")),
        ], temperature: 0.8)
        let list = parseRecommendations(reply)
        guard !list.isEmpty else { throw AIError.emptyReply }
        return list
    }

    static func parseRecommendations(_ text: String) -> [AIRecommendation] {
        struct Item: Decodable { var title: String; var reason: String? }
        if let array = extractJSONArray(text),
           let data = array.data(using: .utf8),
           let items = try? JSONDecoder().decode([Item].self, from: data) {
            var seen = Set<String>()
            return items.compactMap { item in
                let title = item.title.trimmingCharacters(in: .whitespaces)
                guard !title.isEmpty, seen.insert(title).inserted else { return nil }
                return AIRecommendation(title: title, reason: item.reason ?? "")
            }
        }
        return []
    }

    // MARK: - 剧情问答

    /// 详情页问答：带片名/简介上下文的多轮对话（history 为此前问答）。
    static func ask(title: String, overview: String?, meta: String?,
                    history: [AIMessage], question: String) async throws -> String {
        var context = "用户正在看《\(title)》"
        if let meta, !meta.isEmpty { context += "（\(meta)）" }
        context += "。"
        if let overview, !overview.isEmpty {
            context += "简介：\(String(overview.prefix(600)))"
        }
        var messages = [AIMessage(role: "system", content: """
            你是影视问答助手。\(context)\
            回答简洁口语化；涉及关键剧情转折/结局时先提醒有剧透再说；\
            不确定的不要编，明确说不确定。
            """)]
        messages.append(contentsOf: history.suffix(10))
        messages.append(AIMessage(role: "user", content: question))
        return try await chat(messages: messages, temperature: 0.6)
    }

    // MARK: - 工具

    /// 从模型输出里抠出第一个 JSON 数组（容忍 ```json 围栏与前后废话）。
    static func extractJSONArray(_ text: String) -> String? {
        guard let start = text.firstIndex(of: "["),
              let end = text.lastIndex(of: "]"), start < end else { return nil }
        return String(text[start...end])
    }

    private static func dedupe(_ list: [String]) -> [String] {
        var seen = Set<String>()
        return list.compactMap { raw in
            let value = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !value.isEmpty, value.count <= 40, seen.insert(value).inserted
            else { return nil }
            return value
        }
    }
}

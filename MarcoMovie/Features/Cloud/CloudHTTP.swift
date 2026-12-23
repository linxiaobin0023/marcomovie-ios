import Foundation

/// 网盘/媒体库共用 HTTP 层：JSON / 表单请求、Cookie 捕获。
/// 用 ephemeral session 避免系统 Cookie 罐串号；Cookie 由各供应商
/// 显式管理并加密落盘。
enum CloudHTTP {
    static let desktopUA = "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/126.0.0.0 Safari/537.36"
    /// 扫码登录 UA 与安卓版一致（Windows Chrome 126），
    /// 各家 CAS 端点按桌面浏览器形态下发/校验。
    static let qrDesktopUA = "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/126.0.0.0 Safari/537.36"

    private static let session: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 30
        config.httpMaximumConnectionsPerHost = 10
        config.httpShouldSetCookies = false
        config.httpCookieAcceptPolicy = .never
        return URLSession(configuration: config)
    }()

    /// 扫码登录专用会话：TLS 上限压到 1.2。
    /// 实测（2026-12-22 Mac 模拟器 + Clash TUN）：iOS 默认 TLS1.3
    /// 后量子 ClientHello 经 TUN 隧道到 uop.quark.cn 时握手被断
    /// （read_server_hello 阶段 server closed，13s 后 TLS 错误/超时），
    /// 同机 curl 与 macOS URLSession 均正常，UC 端点同栈可通。
    /// 五家扫码端点均支持 TLS1.2，压上限后 ClientHello 变小，
    /// 避开隧道分片/嗅探问题；超时缩到 15s 配合上层重试。
    private static let qrSession: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 15
        config.httpMaximumConnectionsPerHost = 4
        config.httpShouldSetCookies = false
        config.httpCookieAcceptPolicy = .never
        config.tlsMaximumSupportedProtocolVersion = .TLSv12
        return URLSession(configuration: config)
    }()

    /// 网络层瞬时失败（可有限重试）：超时/TLS 中断/连接丢失/DNS。
    static func isTransientNetworkError(_ error: Error) -> Bool {
        guard let urlError = error as? URLError else { return false }
        switch urlError.code {
        case .timedOut, .secureConnectionFailed, .networkConnectionLost,
             .cannotConnectToHost, .cannotFindHost, .dnsLookupFailed,
             .notConnectedToInternet, .internationalRoamingOff,
             .callIsActive, .dataNotAllowed:
            return true
        default:
            return false
        }
    }

    /// 扫码错误发生的阶段。文案必须与阶段一致：轮询/交换阶段
    /// 二维码早已生成并可能已被扫，不能再说「二维码没生成出来」
    /// 误导用户重扫（安卓各阶段文案分开）。
    enum QRErrorContext: Equatable {
        case generate   // 生成二维码
        case poll       // 轮询扫码状态
        case exchange   // 已确认，换取登录凭据（cachedTicket 重试）
    }

    /// 错误中文化：不把英文 URLError 原文甩给用户，给可操作提示。
    /// context 默认生成阶段，兼容旧调用点语义；轮询/交换必须显式传。
    static func chineseMessage(for error: Error,
                               context: QRErrorContext = .generate) -> String {
        if let cloudError = error as? CloudError {
            return cloudError.localizedDescription
        }
        // 阶段动作词：生成/查询状态/换取凭据，拼进各错误文案。
        let action: String
        switch context {
        case .generate: action = "二维码没生成出来"
        case .poll: action = "扫码状态暂时查不到"
        case .exchange: action = "已扫码确认，但登录凭据还没换到"
        }
        if let urlError = error as? URLError {
            switch urlError.code {
            case .timedOut:
                return "网络超时，\(action)。检查网络/代理后点「刷新二维码」，或在下方手动粘贴 Cookie。"
            case .secureConnectionFailed, .serverCertificateUntrusted,
                 .serverCertificateHasBadDate, .serverCertificateHasUnknownRoot,
                 .serverCertificateNotYetValid, .clientCertificateRejected,
                 .clientCertificateRequired:
                return "安全连接失败（TLS），\(action)，多为代理/TUN 出口拦截。可换网络或把该网盘域名设为直连后刷新，或在下方手动粘贴 Cookie。"
            case .notConnectedToInternet, .networkConnectionLost,
                 .cannotConnectToHost, .cannotFindHost, .dnsLookupFailed:
                return "网络连不上，\(action)。检查网络/代理后点「刷新二维码」，或在下方手动粘贴 Cookie。"
            case .cancelled:
                return "已取消"
            default:
                switch context {
                case .generate:
                    return "二维码生成失败（网络错误 \(urlError.code.rawValue)），点「刷新二维码」重试，或在下方手动粘贴 Cookie。"
                case .poll:
                    return "扫码状态查询失败（网络错误 \(urlError.code.rawValue)），点二维码刷新重试，或在下方手动粘贴 Cookie。"
                case .exchange:
                    return "登录凭据换取失败（网络错误 \(urlError.code.rawValue)），点二维码重新扫码，或在下方手动粘贴 Cookie。"
                }
            }
        }
        switch context {
        case .generate:
            return "二维码生成失败：\(error.localizedDescription)"
        case .poll:
            return "扫码状态查询失败：\(error.localizedDescription)"
        case .exchange:
            return "登录凭据换取失败：\(error.localizedDescription)"
        }
    }

    struct Response {
        var data: Data
        var status: Int
        var headers: [String: String]
        var setCookies: [String]

        var json: [String: Any]? {
            if let dict = (try? JSONSerialization.jsonObject(with: data))
                as? [String: Any] {
                return dict
            }
            // JSONP 兜底（百度 getqrcode/unicast 带 callback=tangram_guid_…，
            // 响应形如 tangram_guid_123({...})，安卓 parseJsonpOrJson 同理）。
            let text = self.text
            guard let start = text.firstIndex(of: "{"),
                  let end = text.lastIndex(of: "}"), start < end else { return nil }
            let inner = Data(text[start...end].utf8)
            return (try? JSONSerialization.jsonObject(with: inner)) as? [String: Any]
        }
        var text: String { String(data: data, encoding: .utf8) ?? "" }
        /// Set-Cookie 合并成 Cookie 头形态（只取 name=value）。
        var cookieHeader: String {
            setCookies.compactMap { raw -> String? in
                let pair = raw.split(separator: ";").first.map(String.init) ?? ""
                return pair.contains("=") ? pair.trimmingCharacters(in: .whitespaces) : nil
            }.joined(separator: "; ")
        }
    }

    static func request(_ urlString: String,
                        method: String = "GET",
                        headers: [String: String] = [:],
                        jsonBody: [String: Any]? = nil,
                        formBody: [String: String]? = nil,
                        rawBody: Data? = nil,
                        forQRLogin: Bool = false,
                        cookieJar: QRLoginCookieJar? = nil,
                        timeout: TimeInterval? = nil) async throws -> Response {
        guard let url = URL(string: urlString) else {
            throw CloudError.message("地址无效：\(urlString)")
        }
        var req = URLRequest(url: url)
        req.httpMethod = method
        if let timeout { req.timeoutInterval = timeout }
        req.setValue(forQRLogin ? qrDesktopUA : desktopUA, forHTTPHeaderField: "User-Agent")
        for (key, value) in headers { req.setValue(value, forHTTPHeaderField: key) }
        // 扫码会话 Cookie 罐：回送已收集 Cookie（显式 Cookie 头优先合并）。
        if let cookieJar, !cookieJar.cookieHeader.isEmpty {
            let merged = mergeCookies(old: cookieJar.cookieHeader,
                                      new: headers["Cookie"] ?? "")
            req.setValue(merged, forHTTPHeaderField: "Cookie")
        }
        if let jsonBody {
            req.httpBody = try JSONSerialization.data(withJSONObject: jsonBody)
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        } else if let formBody {
            req.httpBody = formBody
                .map { "\(percentEncode($0.key))=\(percentEncode($0.value))" }
                .joined(separator: "&").data(using: .utf8)
            req.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        } else if let rawBody {
            req.httpBody = rawBody
        }
        let (data, urlResponse) = try await (forQRLogin ? qrSession : session).data(for: req)
        let http = urlResponse as? HTTPURLResponse
        var headerDict: [String: String] = [:]
        http?.allHeaderFields.forEach { key, value in
            headerDict[String(describing: key).lowercased()] = String(describing: value)
        }
        // Set-Cookie 可能被合并成逗号分隔的一条；按 cookie 名边界拆分。
        var cookies: [String] = []
        if let raw = headerDict["set-cookie"] {
            cookies = splitSetCookie(raw)
        }
        let response = Response(data: data, status: http?.statusCode ?? 0,
                                headers: headerDict, setCookies: cookies)
        cookieJar?.absorb(cookieHeader: response.cookieHeader)
        return response
    }

    static func percentEncode(_ value: String) -> String {
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-._~")
        return value.addingPercentEncoding(withAllowedCharacters: allowed) ?? value
    }

    /// 合并新旧 Cookie 头（新值覆盖同名）。
    static func mergeCookies(old: String, new: String) -> String {
        var dict: [String: String] = [:]
        var order: [String] = []
        for source in [old, new] {
            for part in source.split(separator: ";") {
                let pair = part.trimmingCharacters(in: .whitespaces)
                guard let eq = pair.firstIndex(of: "=") else { continue }
                let name = String(pair[..<eq])
                if dict[name] == nil { order.append(name) }
                dict[name] = String(pair[pair.index(after: eq)...])
            }
        }
        return order.map { "\($0)=\(dict[$0] ?? "")" }.joined(separator: "; ")
    }

    private static func splitSetCookie(_ raw: String) -> [String] {
        // 形如 "a=1; Path=/; Expires=Wed, 21 Oct 2026 07:28:00 GMT, b=2; Path=/"
        // 逗号后跟 "name=" 才视为新 cookie 起点。
        var result: [String] = []
        var current = ""
        let chars = Array(raw)
        var i = 0
        while i < chars.count {
            if chars[i] == ",", i + 2 < chars.count {
                // 向后看是否匹配 name=
                var j = i + 1
                while j < chars.count, chars[j] == " " { j += 1 }
                var k = j
                while k < chars.count, chars[k].isLetter || chars[k].isNumber || chars[k] == "_" || chars[k] == "-" { k += 1 }
                if k > j, k < chars.count, chars[k] == "=" {
                    result.append(current.trimmingCharacters(in: .whitespaces))
                    current = ""
                    i = j
                    continue
                }
            }
            current.append(chars[i])
            i += 1
        }
        let last = current.trimmingCharacters(in: .whitespaces)
        if !last.isEmpty { result.append(last) }
        return result
    }
}

// MARK: - JSON 取值小工具（供应商响应字段类型不一）

extension Dictionary where Key == String, Value == Any {
    func str(_ key: String) -> String? {
        if let value = self[key] as? String { return value }
        if let value = self[key] as? NSNumber { return value.stringValue }
        return nil
    }
    func int(_ key: String) -> Int? {
        if let value = self[key] as? NSNumber { return value.intValue }
        if let value = self[key] as? String { return Int(value) }
        return nil
    }
    func int64(_ key: String) -> Int64? {
        if let value = self[key] as? NSNumber { return value.int64Value }
        if let value = self[key] as? String { return Int64(value) }
        return nil
    }
    func dict(_ key: String) -> [String: Any]? { self[key] as? [String: Any] }
    func array(_ key: String) -> [[String: Any]] {
        (self[key] as? [[String: Any]]) ?? []
    }
    func bool(_ key: String) -> Bool {
        if let value = self[key] as? Bool { return value }
        if let value = self[key] as? NSNumber { return value.boolValue }
        return false
    }
}

// MARK: - 扫码轮询错误封顶策略（纯决策，单测覆盖）

/// 轮询一轮抛错后的去留决策。
///
/// 安卓行为：已拿到 ticket（cachedTicket）进入换 Cookie 阶段后
/// 无限重试（3s 续轮），不因连续失败判死——慢热登录/服务端
/// 短暂抖动时用户已经扫码确认，判过期等于逼用户重扫。
/// iOS 旧实现所有错误共用 5 次封顶，交换阶段同样被判死。
///
/// 对齐取舍：交换失败单独计数、上限放宽到 20 次（3s 节奏约
/// 1 分钟，叠加请求超时更久），既不误杀慢热登录，也不无限
/// 挂死在已失效 ticket 上；普通轮询网络错误保留 5 次封顶，
/// 快速进入可点击刷新态。两类计数互不污染：交换失败不计入
/// 轮询封顶，轮询失败也不消耗交换额度。
enum QRPollErrorPolicy: Equatable {
    /// 普通轮询失败，未封顶，续轮。
    case retryPoll(attempt: Int)
    /// 交换凭据失败，未封顶，保留 cachedTicket 续轮重试交换。
    case retryExchange(attempt: Int)
    /// 普通轮询连续失败封顶，进过期遮罩可点击刷新。
    case giveUpPoll
    /// 交换连续失败封顶，进过期遮罩可点击刷新（重新扫码）。
    case giveUpExchange

    /// 交换阶段单独上限（安卓无限重试的 iOS 有界对齐）。
    static let maxExchangeErrors = 20

    /// - Parameters:
    ///   - hasCachedTicket: 本轮失败时是否已持有 ticket
    ///     （true 即失败发生在换凭据阶段）。
    ///   - pollErrors: 含本轮在内的连续普通轮询失败次数。
    ///   - exchangeErrors: 含本轮在内的连续交换失败次数。
    /// 调用方只递增与本轮阶段对应的计数器。
    static func decide(hasCachedTicket: Bool,
                       pollErrors: Int,
                       exchangeErrors: Int) -> QRPollErrorPolicy {
        if hasCachedTicket {
            return exchangeErrors >= maxExchangeErrors
                ? .giveUpExchange
                : .retryExchange(attempt: exchangeErrors)
        }
        return pollErrors >= QRLoginPolling.maxConsecutiveErrors
            ? .giveUpPoll
            : .retryPoll(attempt: pollErrors)
    }

    /// 本决策对应的错误文案语境（交换失败不说「二维码没生成」）。
    var errorContext: CloudHTTP.QRErrorContext {
        switch self {
        case .retryExchange, .giveUpExchange: return .exchange
        case .retryPoll, .giveUpPoll: return .poll
        }
    }

    var isGiveUp: Bool {
        switch self {
        case .giveUpPoll, .giveUpExchange: return true
        case .retryPoll, .retryExchange: return false
        }
    }
}

// MARK: - 二维码本地过期策略（纯决策，单测覆盖）

/// 本地 TTL 只作兜底，服务端过期码（如夸克/UC 50004002）为准。
///
/// 安卓没有 300s 本地判死（以服务端状态为准）；iOS 旧实现
/// 本地 300s 直接进过期遮罩，用户同机存相册→切 App 扫码→
/// 回来确认的慢流程会被本地时钟判死，哪怕服务端码还活着。
///
/// 取舍：300s 后只给软提示（不遮罩、继续轮询），900s 才进
/// 过期遮罩兜底——防服务端永不回过期码时无限轮询僵尸码。
/// 代价是真死码在服务端沉默时最多多轮询到 900s，软提示 +
/// 点二维码随时手动刷新可解。交换阶段（已有 cachedTicket）
/// 本地过期永不判死，去留只由 QRPollErrorPolicy 交换封顶管。
enum QRLocalExpiryPolicy: Equatable {
    /// 正常轮询。
    case active
    /// 超过软提示线：提示可能已过期，但继续轮询、不遮罩。
    case softNotice
    /// 超过兜底线：进过期遮罩，点击刷新。
    case expiredFallback

    /// 软提示线（旧本地 TTL，降级为只提示）。
    static let softNoticeAfter: TimeInterval = 300
    /// 兜底遮罩线。
    static let fallbackTTL: TimeInterval = 900

    static func decide(age: TimeInterval,
                       hasCachedTicket: Bool) -> QRLocalExpiryPolicy {
        if hasCachedTicket { return .active }
        if age > fallbackTTL { return .expiredFallback }
        if age > softNoticeAfter { return .softNotice }
        return .active
    }
}

// MARK: - 手动凭据校验（纯函数，单测覆盖）

/// 手动粘贴凭据的安卓门槛校验：校验通过才保存，失败给明确
/// 文案且不保存。旧实现零校验，粘错 URL/HTML/未登录占位值
/// 也存成账号，后续浏览/播放才爆错且误导重扫。
///
/// 门槛（安卓逆向）：百度 BDUSS 长度 ≥12；阿里 refresh ≥16
/// 且可从 JSON / ali_token= 包装抽取；夸克/UC Cookie 需含
/// 非空 __pus 或 __puus；115 需 UID/CID/SEID 三者齐全。
/// 通用拒绝：URL、HTML、空值与未登录毒值（null/undefined/
/// 未登录等占位）。凭据原文不进文案、不进日志。
enum ManualCredentialValidator {
    enum Outcome: Equatable {
        /// 校验通过，secrets 为应保存的凭据字典（已抽取/规范化）。
        case valid(secrets: [String: String])
        /// 校验失败，用户可见文案（不回显粘贴内容）。
        case invalid(message: String)
    }

    static func validate(kind: CloudProviderKind, raw: String) -> Outcome {
        let value = normalize(raw)
        if value.isEmpty {
            return .invalid(message: "凭据是空的，请粘贴\(kind.manualCredentialHint)后再保存。")
        }
        if isURLLike(value) {
            return .invalid(message: "粘贴的是链接，不是凭据。请粘贴\(kind.manualCredentialHint)，不要粘贴网址。")
        }
        if isHTMLLike(value) {
            return .invalid(message: "粘贴的是网页内容，不是凭据。请只粘贴\(kind.manualCredentialHint)。")
        }
        if isPoisonValue(value) {
            return .invalid(message: "粘贴的内容不是有效凭据（像是未登录状态的占位值）。请先在浏览器登录\(kind.displayName)后再复制\(kind.manualCredentialHint)。")
        }
        switch kind {
        case .baidu:
            return validateBaidu(value)
        case .aliyun:
            return validateAliyun(value)
        case .quark, .uc:
            return validateQuarkUC(kind: kind, value: value)
        case .pan115:
            return validate115(value)
        case .emby, .jellyfin, .alist:
            return .invalid(message: "\(kind.displayName) 请用服务器地址和账号密码登录，不支持手动粘贴凭据。")
        }
    }

    // MARK: 通用清洗与毒值判定

    /// 去首尾空白/引号与「Cookie:」前缀（从浏览器复制常见形态）。
    static func normalize(_ raw: String) -> String {
        var value = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if value.lowercased().hasPrefix("cookie:") {
            value = String(value.dropFirst("cookie:".count))
                .trimmingCharacters(in: .whitespacesAndNewlines)
        }
        if value.count >= 2,
           (value.hasPrefix("\"") && value.hasSuffix("\""))
            || (value.hasPrefix("'") && value.hasSuffix("'")) {
            value = String(value.dropFirst().dropLast())
                .trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return value
    }

    static func isURLLike(_ value: String) -> Bool {
        let lower = value.lowercased()
        return lower.hasPrefix("http://") || lower.hasPrefix("https://")
            || lower.hasPrefix("www.")
    }

    static func isHTMLLike(_ value: String) -> Bool {
        let lower = value.lowercased()
        return lower.hasPrefix("<!doctype") || lower.hasPrefix("<html")
            || lower.contains("</") || lower.contains("<body")
            || lower.contains("<div")
    }

    /// 未登录/占位毒值：整串等于占位词，或关键值本身是占位词
    /// （后者在各家校验里对抽取值再查一次）。
    static func isPoisonValue(_ value: String) -> Bool {
        let lower = value.trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        let poison: Set<String> = [
            "null", "undefined", "none", "nil", "false", "0",
            "未登录", "请先登录", "请登录", "未登陆", "请先登陆",
            "not logged in", "login required", "unauthorized",
        ]
        return poison.contains(lower)
    }

    /// Cookie 串解析为 name→value（同名后值覆盖；值可含 =）。
    static func cookiePairs(_ cookie: String) -> [String: String] {
        var pairs: [String: String] = [:]
        for part in cookie.split(separator: ";") {
            let pair = part.trimmingCharacters(in: .whitespaces)
            guard let eq = pair.firstIndex(of: "=") else { continue }
            let name = String(pair[..<eq])
                .trimmingCharacters(in: .whitespaces)
            let val = String(pair[pair.index(after: eq)...])
                .trimmingCharacters(in: .whitespaces)
            if !name.isEmpty { pairs[name] = val }
        }
        return pairs
    }

    private static func isUsableValue(_ value: String?) -> Bool {
        guard let value else { return false }
        let trimmed = value.trimmingCharacters(in: .whitespaces)
        return !trimmed.isEmpty && !isPoisonValue(trimmed)
    }

    // MARK: 各家门槛

    private static func validateBaidu(_ value: String) -> Outcome {
        let bduss: String
        if value.contains("BDUSS=") {
            guard let extracted = cookiePairs(value)["BDUSS"],
                  isUsableValue(extracted) else {
                return .invalid(message: "Cookie 里 BDUSS 是空的或无效。请粘贴含 BDUSS 的完整 Cookie，或只粘贴 BDUSS 值。")
            }
            bduss = extracted
        } else if value.contains(";") || value.contains("=") {
            // 形似 Cookie 但没有 BDUSS：存了也登不上。
            return .invalid(message: "这串 Cookie 里没有 BDUSS。请粘贴含 BDUSS 的完整 Cookie，或只粘贴 BDUSS 值。")
        } else {
            bduss = value
        }
        guard bduss.count >= 12 else {
            return .invalid(message: "BDUSS 太短（至少 12 位），像是粘贴不完整。请重新复制完整的 BDUSS 或含 BDUSS 的 Cookie。")
        }
        guard !bduss.contains(where: { $0.isWhitespace }) else {
            return .invalid(message: "BDUSS 里有空格，像是粘贴了说明文字。请只粘贴 BDUSS 值本身，或含 BDUSS 的完整 Cookie。")
        }
        // 完整 Cookie 原样保存；裸 BDUSS 原样保存（使用侧会补 BDUSS=）。
        return .valid(secrets: ["cookie": value])
    }

    private static func validateAliyun(_ value: String) -> Outcome {
        guard let token = extractAliyunRefreshToken(value) else {
            return .invalid(message: "没找到 refresh_token。请粘贴 refresh_token 本身，或含 refresh_token 的 JSON / ali_token= 包装。")
        }
        guard isUsableValue(token), token.count >= 16 else {
            return .invalid(message: "refresh_token 太短（至少 16 位），像是粘贴不完整或未登录的占位值。请重新复制完整的 refresh_token。")
        }
        guard !token.contains(where: { $0.isWhitespace }) else {
            return .invalid(message: "refresh_token 里有空格，像是粘贴了说明文字。请只粘贴 refresh_token 本身。")
        }
        return .valid(secrets: ["refreshToken": token])
    }

    /// 阿里 refresh 抽取：JSON（refresh_token/refreshToken/
    /// ali_token 键，含嵌套）→ ali_token=/refresh_token= 包装
    /// → 裸值。JSON 形但无目标键返回 nil（不把整串 JSON 当 token）。
    static func extractAliyunRefreshToken(_ value: String) -> String? {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.hasPrefix("{") {
            guard let data = trimmed.data(using: .utf8),
                  let object = try? JSONSerialization.jsonObject(with: data),
                  let dict = object as? [String: Any] else {
                return nil
            }
            return findToken(in: dict)
        }
        for key in ["ali_token=", "refresh_token=", "refreshToken="] {
            if let range = trimmed.range(of: key) {
                let rest = trimmed[range.upperBound...]
                let token = rest.split(whereSeparator: {
                    $0 == ";" || $0 == "&" || $0.isWhitespace
                        || $0 == "\"" || $0 == "'"
                }).first.map(String.init) ?? ""
                return token.isEmpty ? nil : token
            }
        }
        // 形似 Cookie/键值串但无目标键：不是裸 token。
        if trimmed.contains(";") { return nil }
        return trimmed
    }

    private static func findToken(in dict: [String: Any]) -> String? {
        for key in ["refresh_token", "refreshToken", "ali_token"] {
            if let token = dict[key] as? String, !token.isEmpty {
                return token
            }
        }
        for nested in dict.values {
            if let child = nested as? [String: Any],
               let token = findToken(in: child) {
                return token
            }
        }
        return nil
    }

    private static func validateQuarkUC(kind: CloudProviderKind,
                                        value: String) -> Outcome {
        let pairs = cookiePairs(value)
        guard isUsableValue(pairs["__pus"]) || isUsableValue(pairs["__puus"]) else {
            return .invalid(message: "\(kind.displayName) Cookie 里没有 __pus 或 __puus，像是未登录时复制的。请先在浏览器登录\(kind.displayName)，再复制完整 Cookie。")
        }
        return .valid(secrets: ["cookie": value])
    }

    private static func validate115(_ value: String) -> Outcome {
        let pairs = cookiePairs(value)
        let missing = ["UID", "CID", "SEID"].filter { !isUsableValue(pairs[$0]) }
        guard missing.isEmpty else {
            return .invalid(message: "115 Cookie 缺少 \(missing.joined(separator: "/"))，三者（UID/CID/SEID）齐全才能登录。请先在浏览器登录 115，再复制完整 Cookie。")
        }
        return .valid(secrets: ["cookie": value])
    }
}

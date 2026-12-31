import Foundation

/// 敏感数据脱敏：备份导出与日志导出共用。
///
/// 备份里源 ext / headers / 订阅 URL 常带 Authorization、Cookie、token 等
/// 凭据，日志里 HTTP 全 URL 与请求头同样可能带凭据；离开本机的副本
/// （分享文件、WebDAV、剪贴板）一律先过这里。只删凭据键/参数，
/// 保留地址与普通参数，备份仍可恢复使用（凭据需重新填写）。
enum SensitiveDataRedactor {

    // MARK: - 敏感键判定

    /// 归一化后包含这些片段的键视为凭据（Authorization / X-Api-Key /
    /// refresh_token / Set-Cookie 等变体一并命中）。
    private static let sensitiveFragments = [
        "authorization", "cookie", "token", "secret", "password", "passwd",
        "apikey", "accesskey", "privatekey", "credential", "authkey",
        "sessionid", "signature", "passphrase", "jwt", "csrf", "xsrf",
        "bduss", "stoken", "ndus", "appsecret", "clientsecret",
        "refreshtoken", "accesstoken", "idtoken", "bearertoken",
        "otpsecret", "totp", "private", "certkey", "signkey",
        // 生态短凭据名：ticket= / __puus= 等带前后缀变体一并命中。
        "ticket", "puus",
    ]
    /// 归一化后与这些完全相等的键视为凭据（避免误伤 key/siteKey 等普通键）。
    private static let sensitiveExactKeys: Set<String> = [
        "auth", "sign", "pwd", "bearer", "session",
        // 裸 key（?key= / "key": / Key 头）是常见凭据名，此前漏删；
        // 只精确匹配，siteKey/monkey 等普通键不误伤。
        "key", "sid", "cid", "uid", "pin", "otp", "code",
        "xapikey", "xauthtoken", "xaccesstoken",
        // 短参数名：订阅私有 ?k=、网盘 SEID 等，此前脱敏漏口（A13）。
        "k", "seid",
    ]

    static func isSensitiveKey(_ key: String) -> Bool {
        let normalized = key.lowercased().filter { $0.isLetter || $0.isNumber }
        if sensitiveExactKeys.contains(normalized) { return true }
        return sensitiveFragments.contains { normalized.contains($0) }
    }

    /// 删除 headers 中的 Authorization / Cookie / token 等凭据键。
    static func scrubHeaders(_ headers: [String: String]) -> [String: String] {
        headers.filter { !isSensitiveKey($0.key) }
    }

    // MARK: - URL / ext 脱敏

    /// 展示用地址：只显 host（非默认端口保留端口便于区分局域网服务），
    /// 路径/query/fragment/userinfo 一律不展示，与插件更新地址同标准。
    /// 非远程地址（本地路径/类名/空）返回占位文案，不回显原文。
    static func displayHost(for raw: String?) -> String {
        guard let raw else { return "（无远程地址）" }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let components = URLComponents(string: trimmed),
              let host = components.host, !host.isEmpty else {
            return "（无远程地址）"
        }
        if let port = components.port {
            return "\(host):\(port)"
        }
        return host
    }

    /// 去掉 URL 的 userinfo 与敏感查询参数（token/sign/…），其余原样保留。
    /// 非 URL 字符串退回 key=value 形态的正则脱敏。
    static func scrubURLString(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard var components = URLComponents(string: trimmed),
              components.scheme != nil, components.host != nil else {
            return scrubKeyValueText(raw)
        }
        components.user = nil
        components.password = nil
        components.path = scrubPath(components.path)
        if let items = components.queryItems {
            // 敏感参数删；其余参数值若双重编码藏了凭据
            // （%2574oken%253D…）或内嵌带凭据 URL，递归脱敏。
            let kept = items.compactMap { item -> URLQueryItem? in
                if isSensitiveKey(item.name) { return nil }
                guard let value = item.value else { return item }
                return URLQueryItem(name: item.name,
                                    value: scrubEncodedValue(value))
            }
            components.queryItems = kept.isEmpty ? nil : kept
        }
        if let fragment = components.fragment, fragment.contains("=") {
            components.fragment = scrubKeyValueText(fragment)
        }
        return components.string ?? scrubKeyValueText(raw)
    }

    /// 路径凭据：/token/<值>/、JWT 段、长 hex/base64 段一律 ***。
    static func scrubPath(_ path: String) -> String {
        guard path.contains("/") else { return path }
        var segments = path.split(separator: "/", omittingEmptySubsequences: false)
            .map(String.init)
        for i in segments.indices {
            let segment = segments[i]
            if i > 0, isSensitiveKey(segments[i - 1]), !segment.isEmpty {
                segments[i] = "***"
            } else if looksLikeBareCredential(segment) {
                segments[i] = "***"
            }
        }
        return segments.joined(separator: "/")
    }

    /// 裸凭据形态：JWT（三段 base64url）、版本化票据（v1./v2.<token>）或 ≥32 位
    /// hex/base64url 混合串。普通集名/文件名（带扩展名、短）不命中。
    static func looksLikeBareCredential(_ text: String) -> Bool {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard t.count >= 20, !t.contains(" "), !t.contains("/") else {
            return false
        }
        let dotParts = t.split(separator: ".", omittingEmptySubsequences: false)
        if dotParts.count == 3,
           dotParts.allSatisfy({ $0.count >= 8
               && $0.allSatisfy { $0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" } }) {
            return true
        }
        // 版本化不透明票据（如 v2.<base64url/hex>，≥20 字符且含字母与数字）。
        if dotParts.count == 2 {
            let prefix = dotParts[0]
            let body = dotParts[1]
            if (prefix.hasPrefix("v") || prefix.hasPrefix("V")),
               prefix.count >= 2,
               prefix.dropFirst().allSatisfy(\.isNumber),
               body.count >= 20,
               body.allSatisfy({ $0.isLetter || $0.isNumber || "-_~+/=".contains($0) }),
               body.contains(where: \.isLetter),
               body.contains(where: \.isNumber) {
                return true
            }
        }
        guard t.count >= 32 else { return false }
        let charsetOK = t.allSatisfy {
            $0.isLetter || $0.isNumber || "-_~+/=".contains($0)
        }
        let hasLetter = t.contains(where: \.isLetter)
        let hasDigit = t.contains(where: \.isNumber)
        // 带文件扩展名的长文件名不误伤。
        let hasExtension = t.contains(".")
            && (t.split(separator: ".").last?.count ?? 99) <= 5
        return charsetOK && hasLetter && hasDigit && !hasExtension
    }

    private static func isHTTPURLPrefix(_ text: String) -> Bool {
        let lower = text.lowercased()
        return lower.hasPrefix("http://") || lower.hasPrefix("https://")
    }

    /// 嵌套/编码值脱敏：检查原值（URLComponents 已解过一层 percent-encoding）及最多
    /// 3 层 percent-decode，任一层露出 JSON/URL/敏感键/裸凭据即返回脱敏形态；
    /// 纯普通值原样保留（不改变正常参数编码）。
    static func scrubEncodedValue(_ value: String) -> String {
        var current = value
        for layer in 0...3 {
            if layer > 0 {
                guard let next = current.removingPercentEncoding,
                      next != current else { break }
                current = next
            }
            let trimmed = current.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.hasPrefix("{") || trimmed.hasPrefix("[") {
                return scrubExtString(trimmed) ?? "***"
            }
            if isHTTPURLPrefix(trimmed) {
                let scrubbedURL = scrubURLString(trimmed)
                return scrubbedURL != trimmed ? scrubbedURL : value
            }
            let scrubbedKV = scrubKeyValueText(current)
            if scrubbedKV != current { return scrubbedKV }
            if looksLikeBareCredential(trimmed) { return "***" }
        }
        return value
    }

    /// ext 可能是 JSON 对象/数组、URL 或 key=value 串：
    /// JSON 递归删凭据键并脱敏其中的 URL 值；URL 删敏感参数；其余正则脱敏。
    static func scrubExtString(_ raw: String?) -> String? {
        guard let raw else { return nil }
        var trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        // 双重编码 ext：%7B%22token%22… 先解码再走正常脱敏。
        if trimmed.contains("%") {
            var decoded = trimmed
            for _ in 0..<3 {
                guard let next = decoded.removingPercentEncoding,
                      next != decoded else { break }
                decoded = next
                let d = decoded.trimmingCharacters(in: .whitespacesAndNewlines)
                if d.hasPrefix("{") || d.hasPrefix("[") || isHTTPURLPrefix(d) {
                    trimmed = d
                    break
                }
            }
        }
        // 裸 token ext（无键名整串即凭据，网盘站常见）整段丢弃；
        // cookie 串（多组 k=v;）同样整段丢弃，不逐键猜。
        if looksLikeBareCredential(trimmed) { return nil }
        if trimmed.contains(";"), trimmed.contains("="),
           trimmed.split(separator: ";").count >= 2,
           !trimmed.hasPrefix("{") {
            return nil
        }
        if trimmed.hasPrefix("{") || trimmed.hasPrefix("["),
           let data = trimmed.data(using: .utf8),
           let object = try? JSONSerialization.jsonObject(with: data) {
            let scrubbed = scrubJSONObject(object)
            if JSONSerialization.isValidJSONObject(scrubbed),
               let out = try? JSONSerialization.data(withJSONObject: scrubbed,
                                                     options: [.sortedKeys]),
               let text = String(data: out, encoding: .utf8) {
                return text
            }
            // JSON 解析成功但回写失败：宁可整段丢弃也不明文导出。
            return nil
        }
        if isHTTPURLPrefix(trimmed) {
            return scrubURLString(trimmed)
        }
        return scrubKeyValueText(raw)
    }

    private static func scrubJSONObject(_ value: Any) -> Any {
        switch value {
        case let dict as [String: Any]:
            var out: [String: Any] = [:]
            for (key, element) in dict where !isSensitiveKey(key) {
                out[key] = scrubJSONObject(element)
            }
            return out
        case let array as [Any]:
            return array.map(scrubJSONObject)
        case let string as String:
            if isHTTPURLPrefix(string.trimmingCharacters(in: .whitespacesAndNewlines)) {
                return scrubURLString(string)
            }
            if looksLikeBareCredential(string) { return "***" }
            let encoded = scrubEncodedValue(string)
            if encoded != string { return encoded }
            return scrubKeyValueText(string)
        default:
            return value
        }
    }

    // MARK: - 文本脱敏（日志 / key=value）

    private static let textPatterns: [(NSRegularExpression, String)] = {
        let keyAlternation = "authorization|cookie|set-cookie|x-api-key|x-auth-token|token|access[_-]?token|refresh[_-]?token|id[_-]?token|secret|app[_-]?secret|client[_-]?secret|password|passwd|passphrase|api[_-]?key|access[_-]?key|private[_-]?key|auth[_-]?key|credential|session[_-]?id|signature|bduss|stoken|jwt|csrf|xsrf|sign|auth|key|sid|ticket|__puus|puus|seid|cid|uid|pwd|code|pin|otp|k"
        let specs: [(String, String)] = [
            // URL userinfo: https://user:pass@host
            (#"([a-zA-Z][a-zA-Z0-9+.-]*://)[^/@\s:]+:[^/@\s]+@"#, "$1***@"),
            // Authorization / Cookie 整行值
            (#"(?i)\b(authorization|cookie|set-cookie)\s*[:=]\s*[^\r\n]+"#, "$1: ***"),
            // Bearer / Basic 凭据
            (#"(?i)\b(bearer|basic)\s+[A-Za-z0-9._~+/=-]{4,}"#, "$1 ***"),
            // key=value / "key": "value" / key: value
            ("(?i)(?<![A-Za-z0-9_-])([\"']?(?:\(keyAlternation))[\"']?\\s*[:=]\\s*[\"']?)[^\\s\"',;}&\\]]+", "$1***"),
            // enc:v1: 密文也不外带
            (#"enc:v1:[A-Za-z0-9+/=]+"#, "enc:v1:***"),
            // 常见 API Key 形态
            (#"\bsk-[A-Za-z0-9_-]{8,}"#, "sk-***"),
        ]
        return specs.compactMap { pattern, template in
            (try? NSRegularExpression(pattern: pattern)).map { ($0, template) }
        }
    }()

    private static let urlInTextRegex = try? NSRegularExpression(
        pattern: #"(?i)\bhttps?://[^\s"'<>\]\)\}，。；：]+"#)

    /// 文本中的完整 http(s) URL 一律 host 化：scheme://host[:port]/…
    /// 路径与参数不入日志/展示（路径本身可含裸 token，参数可含私有 k=）。
    /// 对已 host 化的 `scheme://host[:port]/…` 再次调用严格幂等（不因非 ASCII `…` 退化为 `https://…`）。
    static func hostifyURLs(in text: String) -> String {
        guard let regex = urlInTextRegex else { return text }
        let ns = text as NSString
        var result = ""
        var cursor = 0
        for match in regex.matches(in: text,
                                   range: NSRange(location: 0, length: ns.length)) {
            result += ns.substring(with: NSRange(location: cursor,
                                                 length: match.range.location - cursor))
            let raw = ns.substring(with: match.range)
            // 句末标点不属于 URL，保留在替换结果之后。
            var core = raw
            var suffix = ""
            while let last = core.last, ".,;:!?".contains(last) {
                suffix = String(last) + suffix
                core.removeLast()
            }
            // 已 host 化的 URL 以 `/…` 或 `…` 结尾；`…` 非 ASCII 会令 URLComponents 返回 nil，
            // 先剥尾随 `…` 再解析，保证二次脱敏（如日志导出）不丢 host。
            var parseTarget = core
            while parseTarget.hasSuffix("…") {
                parseTarget.removeLast()
            }
            if let components = URLComponents(string: parseTarget),
               let host = components.host, !host.isEmpty {
                let scheme = components.scheme ?? "https"
                let port = components.port.map { ":\($0)" } ?? ""
                result += "\(scheme)://\(host)\(port)/…\(suffix)"
            } else {
                result += "https://…\(suffix)"
            }
            cursor = match.range.location + match.range.length
        }
        result += ns.substring(from: cursor)
        return result
    }

    /// 日志文本脱敏：完整 URL host 化，凭据键值（含 k/ticket/__puus
    /// 等短参数名）、Authorization/Cookie 替换为 ***，其余保留供排障。
    static func redactLogText(_ text: String) -> String {
        // 快路径：无 URL/键值/凭据形态的普通行零正则开销（日志热路径）。
        let lower = text.lowercased()
        guard lower.contains("http") || lower.contains("=")
                || lower.contains(":")
                || lower.contains("authorization") || lower.contains("cookie")
                || lower.contains("bearer") || lower.contains("basic ")
                || lower.contains("sk-") || lower.contains("enc:v1") else {
            return text
        }
        var result = hostifyURLs(in: text)
        for (regex, template) in textPatterns {
            result = regex.stringByReplacingMatches(
                in: result,
                range: NSRange(result.startIndex..., in: result),
                withTemplate: template)
        }
        return result
    }

    /// key=value 形态脱敏（ext 纯文本 / URL fragment 共用日志规则）。
    static func scrubKeyValueText(_ text: String) -> String {
        redactLogText(text)
    }
}

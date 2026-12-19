import Foundation

/// 网盘/媒体库共用 HTTP 层：JSON / 表单请求、Cookie 捕获。
/// 用 ephemeral session 避免系统 Cookie 罐串号；Cookie 由各供应商
/// 显式管理并加密落盘。
enum CloudHTTP {
    static let desktopUA = "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/126.0.0.0 Safari/537.36"

    private static let session: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 30
        config.httpMaximumConnectionsPerHost = 10
        config.httpShouldSetCookies = false
        config.httpCookieAcceptPolicy = .never
        return URLSession(configuration: config)
    }()

    struct Response {
        var data: Data
        var status: Int
        var headers: [String: String]
        var setCookies: [String]

        var json: [String: Any]? {
            (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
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
                        rawBody: Data? = nil) async throws -> Response {
        guard let url = URL(string: urlString) else {
            throw CloudError.message("地址无效：\(urlString)")
        }
        var req = URLRequest(url: url)
        req.httpMethod = method
        req.setValue(desktopUA, forHTTPHeaderField: "User-Agent")
        for (key, value) in headers { req.setValue(value, forHTTPHeaderField: key) }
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
        let (data, urlResponse) = try await session.data(for: req)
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
        return Response(data: data, status: http?.statusCode ?? 0,
                        headers: headerDict, setCookies: cookies)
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

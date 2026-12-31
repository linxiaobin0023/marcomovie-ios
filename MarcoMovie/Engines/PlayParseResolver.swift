import Foundation

/// 播放解析器调度器：将订阅配置中的 `parses`（type=1 JSON 解析 / type=0 Web 解析）
/// 与 `WebViewEngine.sniff` 统一编排，供 JS / drpy / CSP / Python 引擎在 `parse=1` / `jx=1` 时复用。
enum PlayParseResolver {

    private static let lock = NSLock()
    /// 自测/临时导入（如 ConfigTestRunner 未写入 AppStore）按订阅 id 注册的 parses。
    private static var ephemeralParses: [UUID: [ParseConfig]] = [:]

    static func setEphemeralParses(_ parses: [ParseConfig], for subscriptionId: UUID) {
        lock.lock()
        ephemeralParses[subscriptionId] = parses
        lock.unlock()
    }

    static func clearEphemeralParses(for subscriptionId: UUID) {
        lock.lock()
        ephemeralParses.removeValue(forKey: subscriptionId)
        lock.unlock()
    }

    /// 获取某源可用的 parses：只用所属订阅的，绝不跨订阅借用
    /// （此前回落全部订阅 parses，A 订阅的解析器会收到 B 源的
    /// 播放页 URL，凭据/隐私跨订阅泄漏）。
    static func parses(for config: SourceConfig) -> [ParseConfig] {
        guard let subId = config.subscriptionId else { return [] }
        lock.lock()
        let ephemeral = ephemeralParses[subId]
        lock.unlock()
        if let ephemeral, !ephemeral.isEmpty { return ephemeral }
        return AppStore.shared.subscription(byId: subId)?.parses ?? []
    }

    /// 是否为官方视频平台播放页（直接 WebView 嗅探往往撞登录/下载墙，优先走 parses）。
    static func isOfficialPlatformURL(_ raw: String) -> Bool {
        guard let host = URL(string: raw)?.host?.lowercased() else { return false }
        let domains = [
            "iqiyi.com", "v.qq.com", "qq.com", "youku.com", "mgtv.com",
            "bilibili.com", "b23.tv", "sohu.com", "le.com", "pptv.com", "ixigua.com"
        ]
        return domains.contains { host == $0 || host.hasSuffix("." + $0) }
    }

    /// 按线路 flag 筛选与排序解析器（命中 flag 的靠前，无 flag 限制的通用解析其次）。
    static func rankParses(_ parses: [ParseConfig], flag: String?, type: Int) -> [ParseConfig] {
        let ofType = parses.filter { $0.type == type }
        guard let flag = flag?.trimmingCharacters(in: .whitespacesAndNewlines), !flag.isEmpty else {
            return ofType
        }
        let lower = flag.lowercased()
        let exact = ofType.filter { p in
            !p.flags.isEmpty && p.flags.contains { $0.lowercased() == lower || lower.contains($0.lowercased()) }
        }
        let general = ofType.filter { $0.flags.isEmpty }
        let others = ofType.filter { p in
            !p.flags.isEmpty && !exact.contains(p)
        }
        return exact + general + others
    }

    /// Web 解析器排序：上次成功者（健康记忆）排第一，其余保持配置顺序（纯函数，可单测）。
    static func orderedWebParsers(_ parsers: [ParseConfig],
                                  preferredURL: String?) -> [ParseConfig] {
        guard let preferredURL,
              let idx = parsers.firstIndex(where: { $0.url == preferredURL }), idx > 0
        else { return parsers }
        var ordered = parsers
        ordered.insert(ordered.remove(at: idx), at: 0)
        return ordered
    }

    /// 拼装解析请求 URL（TVBox 惯例：目标 URL 不含 `&` 时直接拼接，含 `&` 时对目标编码防截断）。
    static func buildParseURL(parserBase: String, targetURL: String) -> URL? {
        let encoded: String
        if targetURL.contains("&") || targetURL.contains("#") || targetURL.contains(" ") {
            var allowed = CharacterSet.urlQueryAllowed
            allowed.remove(charactersIn: "&+#")
            encoded = targetURL.addingPercentEncoding(withAllowedCharacters: allowed) ?? targetURL
        } else {
            encoded = targetURL
        }
        return URL(string: parserBase + encoded)
    }

    /// 解析 JSON parser 响应体（纯函数，可直接单测）。
    static func parseJSONResponse(data: Data,
                                  baseHeaders: [String: String],
                                  danmakuURL: String?,
                                  subtitleURL: String? = nil,
                                  originalPageURL: String) -> PlayResult? {
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return nil
        }
        let rawURL = (obj["url"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let urlStr = rawURL, !urlStr.isEmpty,
              urlStr != originalPageURL,
              urlStr.hasPrefix("http://") || urlStr.hasPrefix("https://"),
              let parsed = URL(string: urlStr),
              let host = parsed.host, !host.isEmpty else {
            return nil
        }
        // 防解析器把原始官站页原样回吐造成假阳性。
        if isOfficialPlatformURL(urlStr) && !WebViewSniffLogic.isDirectMediaURL(urlStr) {
            return nil
        }
        var headers = baseHeaders
        if let hDict = obj["header"] as? [String: Any] {
            for (k, v) in hDict {
                if let val = SubscriptionParser.stringValue(v) { headers[k] = val }
            }
        } else if let hDict = obj["headers"] as? [String: Any] {
            for (k, v) in hDict {
                if let val = SubscriptionParser.stringValue(v) { headers[k] = val }
            }
        } else if let hText = obj["header"] as? String,
                  let hData = hText.data(using: .utf8),
                  let hDict = try? JSONSerialization.jsonObject(with: hData) as? [String: Any] {
            for (k, v) in hDict {
                if let val = SubscriptionParser.stringValue(v) { headers[k] = val }
            }
        }
        let format = WebViewSniffLogic.mediaFormat(for: urlStr)
            ?? (urlStr.lowercased().contains(".m3u8") ? "m3u8"
                : (urlStr.lowercased().contains(".mp4") ? "mp4" : nil))
        let dm = SubscriptionParser.stringValue(obj["danmaku"]) ?? danmakuURL
        let subt = SubtitleURLField.extract(
            from: obj, stringValue: SubscriptionParser.stringValue) ?? subtitleURL
        return PlayResult(url: urlStr, headers: headers, format: format,
                          danmakuURL: dm, subtitleURL: subt)
    }

    /// 统一解析入口：根据 `page.jx` 与目标是否官站选择最优路径（JSON 解析 → Web 解析 / 直接 WebView 嗅探）。
    static func resolve(page: PlaySniffNeeded, config: SourceConfig) async throws -> PlayResult {
        let allParses = parses(for: config)
        let jsonParsers = rankParses(allParses, flag: page.flag, type: 1)
        let webParsers = rankParses(allParses, flag: page.flag, type: 0)
        let official = page.jx || isOfficialPlatformURL(page.url)

        // 1) 官站或显式 jx=1：先试 type=1 JSON 解析器（纯 HTTP，毫秒~数秒级）。
        if official && !jsonParsers.isEmpty {
            if let hit = await tryJSONParsers(jsonParsers.prefix(4), page: page, sourceName: config.name) {
                return hit
            }
        }

        // 2) 官站且配置了 type=0 Web 解析器：直接嗅探官站页几乎必撞付费/登录墙，
        //    先走 Web 解析页嗅探。真源回归（2026-12-20）证实五配置无 type=1、
        //    type=0 首位常为已关站解析器、可用者可排第 7，只试前 2 个必挂；
        //    故扩到前 8 个、每次限 7s（命中链实测约 3.3s），成功者记入
        //    健康记忆下次排第一，避免每次先陪死解析器等满超时。
        if official && !webParsers.isEmpty {
            let host = URL(string: page.url)?.host?.lowercased() ?? ""
            let ordered = orderedWebParsers(
                webParsers,
                preferredURL: host.isEmpty ? nil
                    : SourceHealthTracker.shared.preferredParserURL(for: host))
            for parser in ordered.prefix(8) {
                guard let reqURL = buildParseURL(parserBase: parser.url, targetURL: page.url) else {
                    continue
                }
                // 不带 page.headers：页面 Cookie/Authorization
                // 不得发给第三方解析器，只用解析器自带头。
                let headers = parser.headers
                AppLogger.shared.log("PARSE", "Web 解析嗅探 源=\(config.name) 解析=\(parser.name)")
                if var result = try? await WebViewEngine.sniff(
                    url: reqURL.absoluteString, headers: headers, timeout: 7),
                   // 拒绝解析器把官站页原样回吐（冰豆式 base64 回吐）冒充直链。
                   !(isOfficialPlatformURL(result.url)
                     && !WebViewSniffLogic.isDirectMediaURL(result.url)) {
                    if result.danmakuURL == nil { result.danmakuURL = page.danmakuURL }
                    if result.subtitleURL == nil { result.subtitleURL = page.subtitleURL }
                    if !host.isEmpty {
                        SourceHealthTracker.shared.recordPreferredParser(
                            host: host, parserURL: parser.url)
                    }
                    return result
                }
            }
        }

        // 3) 常规路径：直接 WebView 嗅探原页面。
        do {
            var result = try await WebViewEngine.sniff(url: page.url, headers: page.headers)
            if result.danmakuURL == nil { result.danmakuURL = page.danmakuURL }
            if result.subtitleURL == nil { result.subtitleURL = page.subtitleURL }
            return result
        } catch {
            // 4) 非官站直接嗅探失败且还有未尝试过的 JSON 解析器时兜底一轮。
            if !official && !jsonParsers.isEmpty,
               let hit = await tryJSONParsers(jsonParsers.prefix(3), page: page, sourceName: config.name) {
                return hit
            }
            throw error
        }
    }

    /// 并发竞速探测 JSON 解析器：首个返回有效直链的立即胜出并取消其余请求，
    /// 同时记忆该域名最快解析器（下次优先排第一），把最坏 24~48s 串行探测压至 0.4~1.5s。
    private static func tryJSONParsers(_ parsers: ArraySlice<ParseConfig>,
                                       page: PlaySniffNeeded,
                                       sourceName: String) async -> PlayResult? {
        let host = URL(string: page.url)?.host?.lowercased() ?? ""
        var ordered = Array(parsers)
        if !host.isEmpty,
           let preferred = SourceHealthTracker.shared.preferredParserURL(for: host),
           let idx = ordered.firstIndex(where: { $0.url == preferred }), idx > 0 {
            let best = ordered.remove(at: idx)
            ordered.insert(best, at: 0)
        }
        guard !ordered.isEmpty else { return nil }

        return await withTaskGroup(of: (ParseConfig, PlayResult)?.self) { group in
            for parser in ordered {
                guard let reqURL = buildParseURL(parserBase: parser.url, targetURL: page.url) else {
                    continue
                }
                group.addTask {
                    var request = URLRequest(url: reqURL)
                    request.timeoutInterval = 5
                    for (k, v) in parser.headers {
                        request.setValue(v, forHTTPHeaderField: k)
                    }
                    do {
                        let resp = try await HTTPClient.shared.send(request: request)
                        guard (200...299).contains(resp.status), !resp.data.isEmpty else { return nil }
                        if let result = parseJSONResponse(
                            data: resp.data,
                            // 结果头不继承 page.headers（防页面凭据
                            // 随直链扩散），只认解析器响应自带头。
                            baseHeaders: [:],
                            danmakuURL: page.danmakuURL,
                            subtitleURL: page.subtitleURL,
                            originalPageURL: page.url) {
                            return (parser, result)
                        }
                    } catch {
                        if !(error is CancellationError) {
                            AppLogger.shared.log(
                                "PARSE", "JSON 解析跳过 源=\(sourceName) 解析=\(parser.name) err=\(error.localizedDescription)")
                        }
                    }
                    return nil
                }
            }

            while let hit = await group.next() {
                if let (parser, result) = hit {
                    group.cancelAll()
                    if !host.isEmpty {
                        SourceHealthTracker.shared.recordPreferredParser(host: host, parserURL: parser.url)
                    }
                    AppLogger.shared.log(
                        "PARSE", "JSON 并发解析命中 源=\(sourceName) 解析=\(parser.name) url=\(result.url.prefix(100))")
                    return result
                }
            }
            return nil
        }
    }
}

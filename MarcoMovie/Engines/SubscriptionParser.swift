import Foundation

// MARK: - 订阅配置导入（TVBox / CatVod 风格 JSON 配置）
//
// 配置形态（通行格式）：
// {
//   "spider": "https://…/spider.jar",        // CSP 源共用 jar（可带 ;md5;… 后缀）
//   "sites": [
//     { "key": "xxx", "name": "示例", "type": 1, "api": "https://…/provide/vod",
//       "searchable": 1, "quickSearch": 1, "filterable": 0 },
//     { "key": "yyy", "name": "JS源", "type": 3, "api": "https://…/spider.js", "ext": "…" },
//     { "key": "zzz", "name": "CSP源", "type": 3, "api": "csp_XPath", "ext": "…" }
//   ],
//   "lives": [...], "parses": [...]          // 直播接 LiveSourceConfig，解析器接 parses
// }
//
// type 映射：
// - 1（JSON CMS）/ 4（T4 JSON）→ httpCms 引擎
// - 3 且 api 为 drpy 宿主（文件名含 drpy）或 ext 为 .js 规则 → drpy 引擎（JSC 宿主）
// - 3 且 api 以 .js/.mjs 结尾  → JS 引擎（JavaScriptCore）
// - 3 且 api 以 .py 结尾       → python 引擎（CPython XCFramework）
// - 3 其余（csp_ 类名等）       → cspJar（JVM 已接线，jar 取 site.jar 或顶层 spider）
// - 0（XML CMS）/ 其他未知 type → httpCms + enginePending（保留条目，明确标注）
//
// 脏 JSON 容错：BOM、// 与 /* */ 注释、尾逗号、单引号字符串、整体 Base64 编码。

/// 订阅解析结果。
struct ParsedSubscription {
    var spiderJar: String?
    var sites: [SourceConfig]
    var livesCount: Int
    /// 解析成功的直播组（写入 AppStore.liveSources）。
    var liveSources: [LiveSourceConfig] = []
    /// 跳过的直播组数（条目非对象 / 无频道表地址且无内联频道）。
    var skippedLiveCount: Int = 0
    var parsesCount: Int
    var parses: [ParseConfig] = []
    /// 跳过的站点数（条目无法识别 / 同 key 重复），导入结果须提示用户。
    var skippedSiteCount: Int = 0
    /// 跳过的解析器数（非对象 / 地址不合法 / type 非 0、1 聚合占位）。
    var skippedParseCount: Int = 0

    /// 直播导入结果与跳过项的用户提示后缀（无则空串）。
    /// 跳过的直播组绝不能静默丢弃让用户以为全部导入了。
    var noticeSuffix: String {
        var parts: [String] = []
        if !liveSources.isEmpty {
            parts.append("直播 \(liveSources.count) 组已导入")
        }
        if skippedLiveCount > 0 {
            parts.append("跳过无法识别的直播 \(skippedLiveCount) 组")
        }
        if skippedSiteCount > 0 {
            parts.append("跳过无法识别或重复的站点 \(skippedSiteCount) 个")
        }
        if skippedParseCount > 0 {
            parts.append("跳过不支持的解析器 \(skippedParseCount) 个")
        }
        return parts.isEmpty ? "" : "\n" + parts.joined(separator: "；") + "。"
    }
}

enum SubscriptionParser {

    /// 解析订阅配置文本。`baseURL` 为订阅地址，用于解析相对 api/ext/jar。
    /// `subscriptionId` 写入每个源的 subscriptionId。
    static func parse(text: String, baseURL: URL?, subscriptionId: UUID) throws -> ParsedSubscription {
        let root = try parseJSONObject(text: text)
        let spiderSpec = parseJarSpec(stringValue(root["spider"]))
        let spiderJar = resolveURL(spiderSpec.url, base: baseURL)
        let spiderJarMD5 = spiderSpec.md5
        let rawLives = root["lives"] as? [Any] ?? []
        let livesCount = rawLives.count
        var liveSources: [LiveSourceConfig] = []
        var skippedLiveCount = 0
        for element in rawLives {
            guard let dict = element as? [String: Any],
                  var live = LiveSourceConfig.parse(dict: dict, baseURL: baseURL) else {
                skippedLiveCount += 1
                continue
            }
            live.subscriptionId = subscriptionId
            liveSources.append(live)
        }
        let rawParses = root["parses"] as? [Any] ?? []
        let parsesCount = rawParses.count
        let (parses, skippedParseCount) = parseParses(rawParses, base: baseURL)

        // 纯直播订阅（无 sites 只有 lives）同样可导入。
        guard let rawSites = root["sites"] as? [Any] ?? (liveSources.isEmpty ? nil : []) else {
            throw EngineError.parse("这不是订阅配置（没有 sites 源列表）。如果是插件包链接，请用「导入插件包」入口")
        }
        var sites: [SourceConfig] = []
        var seenIdentities = Set<String>()
        var skippedSiteCount = 0
        for (index, element) in rawSites.enumerated() {
            guard let dict = element as? [String: Any] else {
                skippedSiteCount += 1
                continue
            }
            guard let site = parseSite(dict: dict,
                                       index: index,
                                       baseURL: baseURL,
                                       spiderJar: spiderJar,
                                       spiderJarMD5: spiderJarMD5,
                                       subscriptionId: subscriptionId) else {
                skippedSiteCount += 1
                continue
            }
            // 同 siteKey 但 name/api/ext 不同是不同变体（如花卷与
            // 花卷4K），都保留并在合并时分开配 id；只有复合身份
            // 完全重复才折叠首行。旧实现按 key 丢弃后行，刷新后
            // 变体行直接消失（2026-12-27 花卷|4K）。
            let identity = SubscriptionImporter.siteIdentity(site)
            if seenIdentities.contains(identity) {
                skippedSiteCount += 1
                continue
            }
            seenIdentities.insert(identity)
            sites.append(site)
        }
        if sites.isEmpty && liveSources.isEmpty {
            throw EngineError.parse("订阅配置的 sites 为空或全部无法识别")
        }
        return ParsedSubscription(spiderJar: spiderJar,
                                  sites: sites,
                                  livesCount: livesCount,
                                  liveSources: liveSources,
                                  skippedLiveCount: skippedLiveCount,
                                  parsesCount: parsesCount,
                                  parses: parses,
                                  skippedSiteCount: skippedSiteCount,
                                  skippedParseCount: skippedParseCount)
    }

    private static func parseParses(_ rawParses: [Any],
                                    base: URL?) -> (parses: [ParseConfig], skipped: Int) {
        var out: [ParseConfig] = []
        var skipped = 0
        for element in rawParses {
            guard let dict = element as? [String: Any] else {
                skipped += 1
                continue
            }
            let rawURL = stringValue(dict["url"]) ?? ""
            guard let resolved = resolveURL(rawURL, base: base),
                  resolved.hasPrefix("http://") || resolved.hasPrefix("https://") else {
                skipped += 1
                continue
            }
            let type = intValue(dict["type"]) ?? 0
            // 仅保留可执行的 Web(0) 与 JSON(1) 解析器；type=2/3（聚合占位如 "Web"/"Json并发"）跳过。
            guard type == 0 || type == 1 else {
                skipped += 1
                continue
            }
            let name = stringValue(dict["name"]) ?? "解析\(out.count + 1)"
            var headers: [String: String] = [:]
            var flags: [String] = []
            if let ext = dict["ext"] as? [String: Any] {
                if let headerDict = ext["header"] as? [String: Any] {
                    for (k, v) in headerDict {
                        if let val = stringValue(v) { headers[k] = val }
                    }
                }
                if let rawFlags = ext["flag"] as? [Any] {
                    flags = rawFlags.compactMap { stringValue($0) }
                }
            }
            out.append(ParseConfig(name: name, type: type, url: resolved,
                                   headers: headers, flags: flags))
        }
        return (out, skipped)
    }

    private static func parseSite(dict: [String: Any],
                                  index: Int,
                                  baseURL: URL?,
                                  spiderJar: String?,
                                  spiderJarMD5: String?,
                                  subscriptionId: UUID) -> SourceConfig? {
        let key = stringValue(dict["key"]) ?? "site-\(index)"
        let name = stringValue(dict["name"]) ?? key
        let type = intValue(dict["type"]) ?? 3
        let rawAPI = stringValue(dict["api"]) ?? ""
        let api = resolveURL(rawAPI, base: baseURL) ?? rawAPI
        let ext = extString(dict["ext"], base: baseURL)
        let siteJarSpec = parseJarSpec(stringValue(dict["jar"]))
        let siteJar = resolveURL(siteJarSpec.url, base: baseURL)

        let kind: SourceKind
        var jar: String? = nil
        var jarMD5: String? = nil
        var pending = false
        let apiLower = api.lowercased()
        let extLower = (ext ?? "").lowercased()
        switch type {
        case 1, 4:
            kind = .httpCms
        case 3 where apiLower.contains("drpy")
            || (Self.isJSScript(apiLower) && Self.isJSScript(extLower)):
            // drpy 通行形态：api=drpy 宿主脚本、ext=规则 .js（或 ext JSON 含 url）。
            kind = .nodeDrpy
        case 3 where Self.isJSScript(apiLower):
            kind = .quickJS
        case 3 where apiLower.hasSuffix(".py") || apiLower.contains(".py?"):
            kind = .python
        case 3:
            kind = .cspJar
            if let siteJar {
                jar = siteJar
                jarMD5 = siteJarSpec.md5
            } else {
                jar = spiderJar
                jarMD5 = spiderJarMD5
            }
        default:
            // type 0（XML CMS）等暂未支持：保留条目并标注。
            kind = .httpCms
            pending = true
        }

        var headers: [String: String] = [:]
        if let headerDict = dict["header"] as? [String: Any] {
            for (k, v) in headerDict {
                if let value = stringValue(v) { headers[k] = value }
            }
        }

        return SourceConfig(
            name: name,
            kind: kind,
            api: api,
            ext: ext,
            jar: jar,
            jarMD5: jarMD5,
            headers: headers,
            enabled: true,
            order: index,
            siteKey: key,
            subscriptionId: subscriptionId,
            siteType: type,
            searchable: boolValue(dict["searchable"]),
            quickSearch: boolValue(dict["quickSearch"]),
            filterable: boolValue(dict["filterable"]),
            enginePending: pending
        )
    }

    /// JS 脚本地址判定：.js / .mjs（可带查询串，如 danmaku.mjs?k=…）。
    static func isJSScript(_ lowercased: String) -> Bool {
        lowercased.hasSuffix(".js") || lowercased.contains(".js?")
            || lowercased.hasSuffix(".mjs") || lowercased.contains(".mjs?")
    }

    // MARK: - 脏 JSON 修复与解析

    /// 修复常见脏 JSON 后解析为根对象。整体 Base64、根为数组（sites 本体）也兼容。
    static func parseJSONObject(text: String) throws -> [String: Any] {
        var candidate = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if candidate.hasPrefix("\u{FEFF}") {
            candidate = String(candidate.dropFirst())
        }
        // 整体 Base64 编码的配置（TVBox 生态常见）；注释或 HTML 开头直接跳过避免整文拆分。
        if !candidate.hasPrefix("{") && !candidate.hasPrefix("[")
            && !candidate.hasPrefix("//") && !candidate.hasPrefix("/*") && !candidate.hasPrefix("<") {
            let compact = candidate.components(separatedBy: .whitespacesAndNewlines).joined()
            if let data = Data(base64Encoded: compact),
               let decoded = String(data: data, encoding: .utf8),
               decoded.trimmingCharacters(in: .whitespacesAndNewlines).hasPrefix("{") {
                candidate = decoded
            }
        }
        // 先按标准 JSON 试，失败再修复重试，错误信息保留原始原因。
        if let root = try? jsonRoot(candidate) {
            return root
        }
        let repaired = repairDirtyJSON(candidate)
        do {
            return try jsonRoot(repaired)
        } catch {
            throw EngineError.parse("订阅配置不是合法 JSON，无法解析。请确认链接指向订阅配置文件")
        }
    }

    private static func jsonRoot(_ text: String) throws -> [String: Any] {
        guard let data = text.data(using: .utf8) else {
            throw EngineError.parse("配置文本编码异常")
        }
        let object = try JSONSerialization.jsonObject(with: data)
        if let dict = object as? [String: Any] {
            return dict
        }
        if let array = object as? [Any] {
            return ["sites": array]
        }
        throw EngineError.parse("配置根节点不是对象")
    }

    /// 状态机修复：去注释（//、/* */，字符串内不处理）、单引号字符串转双引号、
    /// 去尾逗号。只做这三类确定性修复，不猜测其他结构。
    static func repairDirtyJSON(_ input: String) -> String {
        var output = ""
        output.reserveCapacity(input.count)
        var index = input.startIndex
        let end = input.endIndex

        func peek(_ offset: Int) -> Character? {
            var i = index
            for _ in 0..<offset {
                if i >= end { return nil }
                i = input.index(after: i)
            }
            return i < end ? input[i] : nil
        }

        while index < end {
            let ch = input[index]
            // 双引号字符串：原样拷贝（含转义）。
            if ch == "\"" {
                output.append(ch)
                index = input.index(after: index)
                while index < end {
                    let c = input[index]
                    output.append(c)
                    index = input.index(after: index)
                    if c == "\\", index < end {
                        output.append(input[index])
                        index = input.index(after: index)
                    } else if c == "\"" {
                        break
                    }
                }
                continue
            }
            // 单引号字符串：转双引号，内部双引号转义，\' 还原为 '。
            if ch == "'" {
                output.append("\"")
                index = input.index(after: index)
                while index < end {
                    let c = input[index]
                    index = input.index(after: index)
                    if c == "\\", index < end {
                        let next = input[index]
                        index = input.index(after: index)
                        if next == "'" {
                            output.append("'")
                        } else {
                            output.append("\\")
                            output.append(next)
                        }
                    } else if c == "'" {
                        break
                    } else if c == "\"" {
                        output.append("\\\"")
                    } else {
                        output.append(c)
                    }
                }
                output.append("\"")
                continue
            }
            // 注释。
            if ch == "/", peek(1) == "/" {
                while index < end, input[index] != "\n" {
                    index = input.index(after: index)
                }
                continue
            }
            if ch == "/", peek(1) == "*" {
                index = input.index(after: index)
                index = input.index(after: index)
                while index < end {
                    if input[index] == "*", peek(1) == "/" {
                        index = input.index(after: index)
                        index = input.index(after: index)
                        break
                    }
                    index = input.index(after: index)
                }
                output.append(" ")
                continue
            }
            // 尾逗号：逗号后（跳过空白）紧跟 } 或 ] 则丢弃逗号。
            if ch == "," {
                var look = input.index(after: index)
                while look < end, input[look].isWhitespace {
                    look = input.index(after: look)
                }
                if look < end, input[look] == "}" || input[look] == "]" {
                    index = input.index(after: index)
                    continue
                }
            }
            output.append(ch)
            index = input.index(after: index)
        }
        return output
    }

    /// 响应前 200 字符摘要（压平空白），供非 JSON/加密格式的错误判读。
    static func snippet(_ text: String) -> String {
        let flat = text.components(separatedBy: .whitespacesAndNewlines)
            .filter { !$0.isEmpty }.joined(separator: " ")
        return String(flat.prefix(200))
    }

    // MARK: - 标量容错（与 CmsParser 同口径）

    static func stringValue(_ value: Any?) -> String? {
        guard let value else { return nil }
        if CFGetTypeID(value as CFTypeRef) == CFBooleanGetTypeID() {
            return (value as? Bool) == true ? "true" : "false"
        }
        if let string = value as? String {
            let trimmed = string.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? nil : trimmed
        }
        if let number = value as? NSNumber {
            return number.stringValue
        }
        return nil
    }

    static func intValue(_ value: Any?) -> Int? {
        if let number = value as? NSNumber,
           CFGetTypeID(value as CFTypeRef) != CFBooleanGetTypeID() {
            return number.intValue
        }
        if let string = value as? String {
            return Int(string.trimmingCharacters(in: .whitespaces))
        }
        return nil
    }

    static func boolValue(_ value: Any?) -> Bool? {
        guard let value else { return nil }
        if CFGetTypeID(value as CFTypeRef) == CFBooleanGetTypeID() {
            return value as? Bool
        }
        if let number = value as? NSNumber {
            return number.intValue != 0
        }
        if let string = value as? String {
            switch string.trimmingCharacters(in: .whitespaces).lowercased() {
            case "1", "true", "yes": return true
            case "0", "false", "no": return false
            default: return nil
            }
        }
        return nil
    }

    /// ext 可能是字符串、对象或数组：对象/数组序列化为 JSON 字符串传给引擎；
    /// 字符串若是相对路径则按订阅地址解析。
    private static func extString(_ value: Any?, base: URL?) -> String? {
        guard let value else { return nil }
        if let string = value as? String {
            let trimmed = string.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty { return nil }
            return resolveURL(trimmed, base: base) ?? trimmed
        }
        if JSONSerialization.isValidJSONObject(value),
           let data = try? JSONSerialization.data(withJSONObject: value),
           let text = String(data: data, encoding: .utf8) {
            return text
        }
        return stringValue(value)
    }

    /// spider/jar 字段可能带 ";md5;<hash>" 后缀，分别拆出 URL 与合法 32 位 hex md5。
    static func parseJarSpec(_ raw: String?) -> (url: String?, md5: String?) {
        guard let raw else { return (nil, nil) }
        let parts = raw.components(separatedBy: ";")
        let cleaned = parts.first?.trimmingCharacters(in: .whitespacesAndNewlines)
        let url = (cleaned?.isEmpty == false) ? cleaned : nil
        var md5: String? = nil
        for i in 1..<parts.count {
            if parts[i].trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == "md5",
               i + 1 < parts.count {
                let candidate = parts[i + 1].trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                if candidate.count == 32, candidate.allSatisfy({ $0.isHexDigit }) {
                    md5 = candidate
                }
                break
            }
        }
        return (url, md5)
    }

    /// 相对地址按订阅 URL 解析；已是 http(s) 或非路径形态（csp_ 类名、JSON 串）原样返回。
    static func resolveURL(_ raw: String?, base: URL?) -> String? {
        guard let raw, !raw.isEmpty else { return nil }
        if raw.hasPrefix("http://") || raw.hasPrefix("https://") {
            return raw
        }
        guard let base,
              raw.hasPrefix("./") || raw.hasPrefix("../") || raw.hasPrefix("/") else {
            return raw
        }
        return URL(string: raw, relativeTo: base)?.absoluteString ?? raw
    }
}

// MARK: - 导入格式自动识别

/// 两个导入入口共用：按下载内容识别格式，入口选错自动转对应流程，
/// 不要求用户重贴链接（带 ticket 的链接重复下载可能再次扣费/失效）。
enum ImportPayloadDetector {
    enum Kind: Equatable {
        case pluginPackage
        case subscription
        case unknown
    }

    static func detect(_ data: Data) -> Kind {
        // gzip 包只可能是插件包（订阅配置为明文 JSON）。
        if data.count >= 2, data[data.startIndex] == 0x1f,
           data[data.index(after: data.startIndex)] == 0x8b {
            return .pluginPackage
        }
        guard let obj = try? JSONSerialization.jsonObject(with: data) else {
            return .unknown
        }
        if obj is [Any] { return .subscription }
        guard let dict = obj as? [String: Any] else { return .unknown }
        if dict["manifest"] is [String: Any], dict["schemaVersion"] is NSNumber {
            return .pluginPackage
        }
        if dict["sites"] is [Any] || dict["lives"] is [Any] {
            return .subscription
        }
        return .unknown
    }
}

// MARK: - 订阅导入服务

/// 抓取 + 解析订阅；合并策略为纯函数便于单测。
enum SubscriptionImporter {

    /// 只下载不解析（导入入口自动识别用）：单次下载后按内容分流，
    /// 避免带 ticket 链接被重复请求。非 2xx 错误正文人话化展示。
    static func fetchPayload(urlString: String) async throws -> (data: Data, url: URL) {
        let trimmed = urlString.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URL(string: trimmed),
              url.scheme == "http" || url.scheme == "https" else {
            throw EngineError.invalidConfig("订阅地址不是合法的 http(s) URL（\(SensitiveDataRedactor.displayHost(for: urlString))）")
        }
        var data: Data
        do {
            data = try await HTTPClient.shared.getData(
                url: url, headers: ["Accept": "application/json"])
        } catch let HTTPError.httpStatus(code, body) {
            throw EngineError.network("订阅下载失败："
                + PluginImportFetchPolicy.errorText(
                    statusCode: code, body: Data((body ?? "").utf8)))
        } catch {
            throw EngineError.network("订阅下载失败：\(error.localizedDescription)")
        }
        // 个别订阅入口返回 HTML 跳转页（meta refresh / JS 跳转）：跟随一次。
        let text = String(decoding: data, as: UTF8.self)
        if let target = Self.htmlRedirectTarget(in: text, base: url) {
            AppLogger.shared.log("SUB", "订阅返回 HTML 跳转页，跟随 host=\(target.host ?? "-")")
            if let followed = try? await HTTPClient.shared.getData(url: target) {
                data = followed
            }
        }
        return (data, url)
    }

    /// 下载订阅配置并解析。失败抛 EngineError（可读文案）。
    static func fetch(urlString: String, subscriptionId: UUID) async throws -> ParsedSubscription {
        let (data, url) = try await fetchPayload(urlString: urlString)
        let text = String(decoding: data, as: UTF8.self)
        let parsed = try SubscriptionParser.parse(text: text, baseURL: url, subscriptionId: subscriptionId)
        AppLogger.shared.log("SUB", "订阅解析完成 host=\(url.host ?? "-") sites=\(parsed.sites.count) lives=\(parsed.livesCount) parses=\(parsed.parsesCount) skippedSites=\(parsed.skippedSiteCount) skippedParses=\(parsed.skippedParseCount) liveImported=\(parsed.liveSources.count) skippedLives=\(parsed.skippedLiveCount)")
        return parsed
    }

    private static let htmlRedirectRegexes: [NSRegularExpression] = [
        #"(?i)<meta[^>]+http-equiv\s*=\s*["']refresh["'][^>]+content\s*=\s*["'][^"']*url\s*=\s*([^"'>]+)"#,
        #"(?i)(?:window\.)?location(?:\.href)?\s*=\s*["']([^"']+)["']"#,
        #"(?i)location\.replace\(\s*["']([^"']+)["']"#,
    ].compactMap { try? NSRegularExpression(pattern: $0) }

    /// 从 HTML 跳转页提取目标：meta refresh、location.href/window.location 赋值。
    static func htmlRedirectTarget(in text: String, base: URL) -> URL? {
        let head = String(text.prefix(8192))
        let lowerHead = head.lowercased()
        guard lowerHead.contains("<html") || lowerHead.contains("<!doctype") else {
            return nil
        }
        let rangeAll = NSRange(head.startIndex..., in: head)
        for regex in htmlRedirectRegexes {
            guard let match = regex.firstMatch(in: head, range: rangeAll),
                  match.numberOfRanges > 1,
                  let range = Range(match.range(at: 1), in: head) else { continue }
            let raw = head[range].trimmingCharacters(in: .whitespacesAndNewlines)
            if let resolved = URL(string: raw, relativeTo: base)?.absoluteURL,
               resolved.scheme == "http" || resolved.scheme == "https",
               resolved != base {
                return resolved
            }
        }
        return nil
    }

    /// 站点复合身份：siteKey+name+api+ext。同 key 不同 name/api
    /// 是不同变体（花卷/花卷4K），不能按 key 一刀切折叠。
    static func siteIdentity(_ site: SourceConfig) -> String {
        [site.siteKey ?? "", site.name, site.api, site.ext ?? ""]
            .joined(separator: "\u{1}")
    }

    /// 把新解析的站点合并进现有源列表：
    /// - 与旧行复合身份相同（或唯一可辨认的改名/改址）保留原
    ///   id 与 enabled 状态（收藏/历史/当前源不失效）；
    /// - 同 siteKey 的不同变体各配各的 id，绝不复用同一 UUID
    ///   （旧实现复用致 ForEach id 撞车、点选选到首行，2026-12-27
    ///   真机花卷|4K；上一批按 key 折叠则变体行刷新后消失）；
    /// - 订阅里已消失的源移除；手动添加的源与其它订阅的源不受影响；
    /// - 新源按订阅内顺序排在现有源之后（order 重新编号保持相对序）。
    static func merge(existing: [SourceConfig],
                      subscriptionId: UUID,
                      newSites: [SourceConfig]) -> [SourceConfig] {
        let others = existing.filter { $0.subscriptionId != subscriptionId }
        let oldSub = existing.filter { $0.subscriptionId == subscriptionId }
        var dedupNew: [SourceConfig] = []
        dedupNew.reserveCapacity(newSites.count)
        var seenIdentities = Set<String>()
        for site in newSites {
            if seenIdentities.insert(siteIdentity(site)).inserted {
                dedupNew.append(site)
            }
        }

        // 四轮分级匹配（O(N) 字典索引）：精确复合身份 > 唯一 (key,api,ext) >
        // 唯一 (key,name) > 唯一 key。分轮保证排在前面的模糊项绝不抢走
        // 后面精确匹配项的原 UUID（收藏/历史/当前源不串台）。
        var matchedOld = Array<Int?>(repeating: nil, count: dedupNew.count)
        var usedOld = Set<Int>()

        // Pass 1: 精确复合身份
        var oldByIdentity: [String: [Int]] = [:]
        for (i, old) in oldSub.enumerated() {
            oldByIdentity[siteIdentity(old), default: []].append(i)
        }
        for (j, site) in dedupNew.enumerated() {
            let ident = siteIdentity(site)
            if let bucket = oldByIdentity[ident],
               let oi = bucket.first(where: { !usedOld.contains($0) }) {
                matchedOld[j] = oi
                usedOld.insert(oi)
            }
        }

        // Pass 2: 唯一 key + api + ext
        matchUniqueRemaining(oldSub: oldSub, dedupNew: dedupNew,
                             matchedOld: &matchedOld, usedOld: &usedOld) { site -> KeyAPIExt? in
            guard let key = site.siteKey else { return nil }
            return KeyAPIExt(key: key, api: site.api, ext: site.ext ?? "")
        }
        // Pass 3: 唯一 key + name
        matchUniqueRemaining(oldSub: oldSub, dedupNew: dedupNew,
                             matchedOld: &matchedOld, usedOld: &usedOld) { site -> KeyName? in
            guard let key = site.siteKey else { return nil }
            return KeyName(key: key, name: site.name)
        }
        // Pass 4: 唯一 key（新旧剩余均唯一）
        matchUniqueRemaining(oldSub: oldSub, dedupNew: dedupNew,
                             matchedOld: &matchedOld, usedOld: &usedOld) { $0.siteKey }

        var merged = others
        merged.reserveCapacity(others.count + dedupNew.count)
        var seenIds = Set(others.map(\.id))
        for (j, site) in dedupNew.enumerated() {
            var next = site
            if let oi = matchedOld[j] {
                let old = oldSub[oi]
                next.id = old.id
                next.enabled = old.enabled
            }
            if seenIds.contains(next.id) { next.id = UUID() }
            seenIds.insert(next.id)
            merged.append(next)
        }
        for index in merged.indices {
            merged[index].order = index
        }
        return merged
    }

    private struct KeyAPIExt: Hashable { let key: String; let api: String; let ext: String }
    private struct KeyName: Hashable { let key: String; let name: String }

    private static func matchUniqueRemaining<K: Hashable>(
        oldSub: [SourceConfig],
        dedupNew: [SourceConfig],
        matchedOld: inout [Int?],
        usedOld: inout Set<Int>,
        keyOf: (SourceConfig) -> K?
    ) {
        var oldBuckets: [K: [Int]] = [:]
        var newBuckets: [K: [Int]] = [:]
        for (i, old) in oldSub.enumerated() where !usedOld.contains(i) {
            if let k = keyOf(old) { oldBuckets[k, default: []].append(i) }
        }
        for (j, site) in dedupNew.enumerated() where matchedOld[j] == nil {
            if let k = keyOf(site) { newBuckets[k, default: []].append(j) }
        }
        for (k, newIndices) in newBuckets where newIndices.count == 1 {
            if let oldIndices = oldBuckets[k], oldIndices.count == 1 {
                matchedOld[newIndices[0]] = oldIndices[0]
                usedOld.insert(oldIndices[0])
            }
        }
    }
}

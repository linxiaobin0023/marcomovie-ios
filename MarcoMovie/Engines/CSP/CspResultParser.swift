import Foundation

/// CatVod Spider 返回 JSON → App 模型的解析器（CSP 线 C）。
///
/// Spider 各方法返回 JSON 字符串，字段语义与 JS spider 一致：
/// - home：`{"class":[{"type_id","type_name"}…], "list":[vod…], "filters":{…}}`
/// - category/search：`{"list":[vod…], "page","pagecount","total"}`
/// - detail：`{"list":[vod…]}`，vod 含 `vod_play_from`（`$$$` 分隔线路名）与
///   `vod_play_url`（`$$$` 分隔线路、`#` 分隔集、`$` 分隔集名与地址）
/// - play：url 为单个地址或 [清晰度, 地址, …]，header 为对象或 JSON 文本。
/// - vod 字段：vod_id / vod_name / vod_pic / vod_remarks / vod_year / vod_area /
///   vod_type / vod_content（值可能是数字，统一转字符串）
///
/// 纯函数、无 JVM 依赖，可直接单测；JVM 接入前后行为不变。
enum CspResultParser {

    // MARK: - home / category / search

    static func parseHome(json: String) throws -> (categories: [MediaCategory], items: [MediaItem]) {
        let root = try parseRoot(json)
        var categories: [MediaCategory] = []
        if let classes = root["class"] as? [[String: Any]] {
            for entry in classes {
                guard let id = stringValue(entry["type_id"]),
                      let name = stringValue(entry["type_name"]) else { continue }
                categories.append(MediaCategory(id: id, name: name))
            }
        }
        return (categories, parseItems(root))
    }

    static func parseList(json: String, mediaOnly: Bool = false) throws -> [MediaItem] {
        parseItems(try parseRoot(json), mediaOnly: mediaOnly)
    }

    // MARK: - detail

    static func parseDetail(json: String, fallbackId: String) throws -> MediaDetail {
        let root = try parseRoot(json)
        guard let vod = (root["list"] as? [[String: Any]])?.first else {
            throw EngineError.emptyResult("CSP detail 返回空 list")
        }
        let item = parseItem(vod, fallbackId: fallbackId)
        let fromRaw = stringValue(vod["vod_play_from"]) ?? ""
        let urlRaw = stringValue(vod["vod_play_url"]) ?? ""
        let lineNames = fromRaw.isEmpty ? [] : fromRaw.components(separatedBy: "$$$")
        let lineUrls = urlRaw.isEmpty ? [] : urlRaw.components(separatedBy: "$$$")

        var lines: [PlayLine] = []
        for (index, urls) in lineUrls.enumerated() where !urls.isEmpty {
            let name = index < lineNames.count && !lineNames[index].isEmpty
                ? lineNames[index] : "线路\(index + 1)"
            var episodes: [PlayEpisode] = []
            for part in urls.components(separatedBy: "#") where !part.isEmpty {
                // 集格式「集名$地址」；无 $ 时整段即地址。
                if let dollar = part.firstIndex(of: "$") {
                    let title = String(part[..<dollar])
                    let hint = String(part[part.index(after: dollar)...])
                    episodes.append(PlayEpisode(
                        id: "\(name)-\(episodes.count)", title: title.isEmpty ? "第\(episodes.count + 1)集" : title,
                        urlHint: hint, flag: name))
                } else {
                    episodes.append(PlayEpisode(
                        id: "\(name)-\(episodes.count)", title: "第\(episodes.count + 1)集",
                        urlHint: part, flag: name))
                }
            }
            if !episodes.isEmpty {
                lines.append(PlayLine(id: name, name: name, episodes: episodes))
            }
        }
        return MediaDetail(item: item, lines: lines)
    }

    // MARK: - play

    /// parse=1 交给上层在 JVM 队列外嗅探（PlaySniffNeeded），保留插件请求头与弹幕地址。
    /// 移植 Codex 269c299：清晰度成对数组 + proxy 占位过滤；保留本地 danmakuURL 透传。
    /// localProxyPort 有效时将 `proxy://...` 改写为 `http://127.0.0.1:<port>/proxy?...`。
    static func parsePlay(json: String,
                          episode: PlayEpisode,
                          localProxyPort: Int? = nil) throws -> PlayResult {
        let root = try parseRoot(json)
        // spider 缺网盘 cookie 时典型返回 {url:"", msg:"请先登录夸克…"}：
        // msg 必须透传，否则上层只看到笼统空 url、无法弹窗扫码。
        let message = stringValue(root["msg"]) ?? stringValue(root["message"]) ?? ""
        let url: String
        do {
            url = try playbackURL(root["url"], localProxyPort: localProxyPort)
        } catch {
            let signal = CloudLoginDetector.classify(message: message)
            if signal == .loginRequired || signal == .credentialExpired {
                throw EngineError.cloudLoginRequired(
                    provider: CloudLoginDetector.inferProvider(
                        message: message, urlHint: episode.urlHint,
                        lineName: nil, flag: episode.flag, proxyURL: nil),
                    message: message)
            }
            if !message.isEmpty, case EngineError.emptyResult = error {
                throw EngineError.emptyResult(message)
            }
            throw error
        }
        var rawHeaders = root["header"] as? [String: Any]
        if let text = root["header"] as? String {
            rawHeaders = try? JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any]
        }
        let headers = rawHeaders?.compactMapValues(stringValue) ?? [:]
        let danmaku = stringValue(root["danmaku"])
        let danmakuURL = (danmaku?.hasPrefix("http") == true) ? danmaku : nil
        // 同目录外挂字幕（TVBox subt）：网盘线 spider 发现同名
        // 字幕时回填，此前被丢弃致网盘字幕永远加载不了。
        // proxy:// 形态与播放地址同改写回环代理。
        var subtitleRoot = root
        if let rawSubt = stringValue(root["subt"] ?? root["subtitle"]),
           rawSubt.lowercased().hasPrefix("proxy://"),
           let port = localProxyPort, (1...65535).contains(port) {
            subtitleRoot["subt"] = rewriteProxyScheme(rawSubt, port: port)
        }
        let subtitleURL = SubtitleURLField.extract(
            from: subtitleRoot, stringValue: stringValue)
        let needsParse = (root["parse"] as? NSNumber)?.intValue == 1 || stringValue(root["parse"]) == "1"
        let needsJx = (root["jx"] as? NSNumber)?.intValue == 1 || stringValue(root["jx"]) == "1"
        if needsParse || needsJx {
            throw PlaySniffNeeded(url: url, headers: headers,
                                  danmakuURL: danmakuURL,
                                  subtitleURL: subtitleURL,
                                  jx: needsJx, flag: episode.flag)
        }
        let format = url.lowercased().contains(".m3u8") ? "m3u8"
            : (url.lowercased().contains(".mp4") ? "mp4" : nil)
        return PlayResult(url: url, headers: headers, format: format,
                          danmakuURL: danmakuURL, subtitleURL: subtitleURL)
    }

    private static func playbackURL(_ value: Any?, localProxyPort: Int? = nil) throws -> String {
        let candidates: [String]
        if let pairs = value as? [Any] {
            // 先取地址槽位，再过滤空值，避免把下一组的清晰度标签当成地址。
            candidates = stride(from: 1, to: pairs.count, by: 2).compactMap { pairs[$0] as? String }
        } else if let single = value as? String {
            candidates = [single]
        } else {
            throw EngineError.emptyResult("CSP play 返回空 url")
        }
        var missingProxy = false
        for candidate in candidates {
            var text = candidate.trimmingCharacters(in: .whitespacesAndNewlines)
            if text.lowercased().hasPrefix("proxy://") {
                if let port = localProxyPort, (1...65535).contains(port) {
                    text = rewriteProxyScheme(text, port: port)
                } else {
                    missingProxy = true
                    continue
                }
            }
            // Android 插件未取得宿主代理端口时会拼出 127.0.0.1:-1。
            if text.range(
                of: #"^https?://(127\.0\.0\.1|localhost|\[::1\]):(-1|0)(/|$)"#,
                options: [.regularExpression, .caseInsensitive]) != nil {
                missingProxy = true
                continue
            }
            guard let url = URL(string: text), let scheme = url.scheme?.lowercased(),
                  ["http", "https"].contains(scheme), let host = url.host, !host.isEmpty,
                  (1...65535).contains(url.port ?? 80) else { continue }
            return text
        }
        if missingProxy {
            throw EngineError.invalidConfig("CSP 播放依赖插件本地代理，当前没有可用的代理端口")
        }
        throw EngineError.emptyResult("CSP play 没有返回有效的 HTTP(S) 地址")
    }

    static func rewriteProxyScheme(_ raw: String, port: Int) -> String {
        let rest = String(raw.dropFirst("proxy://".count))
        if rest.isEmpty {
            return "http://127.0.0.1:\(port)/proxy"
        }
        if rest.hasPrefix("?") || rest.hasPrefix("/") {
            return "http://127.0.0.1:\(port)/proxy\(rest)"
        }
        if let qIdx = rest.firstIndex(of: "?"), !rest[..<qIdx].contains("=") {
            return "http://127.0.0.1:\(port)/proxy/\(rest)"
        }
        return "http://127.0.0.1:\(port)/proxy?\(rest)"
    }

    // MARK: - 内部

    private static func parseRoot(_ json: String) throws -> [String: Any] {
        let trimmed = json.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let data = trimmed.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data),
              let root = object as? [String: Any] else {
            throw EngineError.parse("CSP 返回非 JSON：\(String(trimmed.prefix(120)))")
        }
        return root
    }

    private static func parseItems(_ root: [String: Any], mediaOnly: Bool = false) -> [MediaItem] {
        guard let list = root["list"] as? [[String: Any]] else { return [] }
        return list.compactMap { vod in
            guard let id = stringValue(vod["vod_id"]), !id.isEmpty else { return nil }
            // 配置操作和文件夹也可能有 ID、标题和海报，不能当影片补到推荐中（Codex 269c299）。
            if mediaOnly {
                guard let title = stringValue(vod["vod_name"]),
                      !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                      stringValue(vod["vod_tag"])?.lowercased() != "folder" else { return nil }
                if let action = vod["action"], !(action is NSNull),
                   let actionText = stringValue(action), !actionText.isEmpty {
                    return nil
                }
            }
            return parseItem(vod, fallbackId: id)
        }
    }

    private static func parseItem(_ vod: [String: Any], fallbackId: String) -> MediaItem {
        MediaItem(
            id: stringValue(vod["vod_id"]) ?? fallbackId,
            title: stringValue(vod["vod_name"]) ?? "",
            posterURL: stringValue(vod["vod_pic"]),
            remarks: stringValue(vod["vod_remarks"]),
            year: stringValue(vod["vod_year"]),
            area: stringValue(vod["vod_area"]),
            typeName: stringValue(vod["vod_type"]) ?? stringValue(vod["type_name"]),
            description: stringValue(vod["vod_content"]) ?? stringValue(vod["vod_blurb"]),
            rating: MediaItem.parseRating(
                stringValue(vod["vod_score"])
                    ?? stringValue(vod["vod_douban_score"])))
    }

    /// vod 字段值可能是 String / NSNumber，统一转字符串；空串视为 nil。
    private static func stringValue(_ value: Any?) -> String? {
        switch value {
        case let text as String:
            return text.isEmpty ? nil : text
        case let number as NSNumber:
            return number.stringValue
        default:
            return nil
        }
    }
}

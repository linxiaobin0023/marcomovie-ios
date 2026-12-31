import Foundation

// MARK: - WebView 嗅探纯逻辑（无 WebKit 依赖，可直接单测）
//
// 包含：直链判定、候选评分、播放头合并、ext 规则解析（JSON 子集 +
// drpy 常见字段）、URL 模板展开、提取结果 JSON → 模型映射。
// 真正的 WKWebView 会话在 WebViewEngine.swift，注入脚本在 WebViewScripts.swift。

/// play 返回 parse=1 时的内部信号：url 仍是待嗅探的页面地址。
/// 同步解析函数（JSEngine.parsePlayResult 等）抛此错误，异步 play() 调用处
/// 捕获后改走 `WebViewEngine.sniff(url:headers:)`；未捕获时 errorDescription
/// 也能直接展示给用户，不会把页面地址假装成直链。
struct PlaySniffNeeded: Error, LocalizedError {
    var url: String
    var headers: [String: String]
    /// CSP / JS play 透传的弹幕地址（嗅探/解析后回填 PlayResult，本地 danmaku 透传不丢）。
    var danmakuURL: String? = nil
    /// CSP / JS play 透传的同目录字幕地址（TVBox subt，
    /// 嗅探/解析后回填 PlayResult 不丢）。
    var subtitleURL: String? = nil
    /// jx=1 信号：官站链接优先交由订阅 parses 解析器处理。
    var jx: Bool = false
    /// 播放线路名（匹配 parses[].flags）。
    var flag: String? = nil
    var errorDescription: String? {
        "播放地址需 WebView 嗅探（parse=1）：\(url)"
    }
}

enum WebViewSniffLogic {

    /// 可直接交给播放器的媒体扩展名（路径后缀判定）。
    static let mediaExtensions: Set<String> = [
        "m3u8", "mp4", "flv", "mkv", "mov", "webm", "avi", "wmv", "mpd", "m4v", "3gp",
    ]

    /// 是否为媒体直链：http(s) 且路径以媒体扩展名结尾。
    /// 查询串里带 .m3u8（如 /play?u=a.m3u8）不算——那是页面地址。
    static func isDirectMediaURL(_ string: String) -> Bool {
        mediaFormat(for: string) != nil
    }

    /// 直链格式（"m3u8"/"mp4"…），非直链返回 nil。
    static func mediaFormat(for string: String) -> String? {
        let trimmed = string.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix("http://") || trimmed.hasPrefix("https://"),
              let url = URL(string: trimmed) else { return nil }
        let ext = url.pathExtension.lowercased()
        return mediaExtensions.contains(ext) ? ext : nil
    }

    /// 嗅探候选评分：越高越像正片直链。<=0 表示拒绝（非媒体/广告/分片）。
    /// source 取值与注入脚本一致：video / source / fetch / xhr / performance / dom / navigation。
    static func score(candidateURL: String, source: String) -> Int {
        let trimmed = candidateURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix("http://") || trimmed.hasPrefix("https://"),
              let url = URL(string: trimmed) else { return 0 }
        let lower = trimmed.lowercased()
        let path = url.path.lowercased()
        let ext = url.pathExtension.lowercased()

        // 明确不是媒体的资源直接拒绝。
        let rejected: Set<String> = ["jpg", "jpeg", "png", "gif", "webp", "svg", "ico",
                                     "css", "js", "json", "html", "htm", "php", "asp",
                                     "aspx", "jsp", "txt", "xml", "woff", "woff2", "ttf"]
        if rejected.contains(ext) { return 0 }

        var value = 0
        switch ext {
        case "m3u8": value += 60
        case "mp4", "m4v": value += 55
        case "mpd": value += 50
        case "flv": value += 45
        case "mkv": value += 40
        case "mov", "webm", "avi", "wmv", "3gp": value += 35
        case "ts", "m4s": value += 5 // 多半是分片，不是入口
        default:
            // 路径无扩展名但整串含 .m3u8（如 CDN 签名路径 /hls/x.m3u8/…）。
            if lower.contains(".m3u8") { value += 50 }
            else if lower.contains(".mp4") { value += 40 }
            else if source == "video" || source == "navigation" { value += 30 }
            else { return 0 }
        }

        switch source {
        case "video": value += 30
        case "source", "navigation": value += 25
        case "fetch", "xhr": value += 15
        case "performance": value += 10
        case "dom": value += 5
        default: break
        }

        // 广告/预告/占位特征降权（不直接拒绝，避免误杀正片路径含 ad 段）。
        let adMarkers = ["doubleclick", "googlesyndication", "/ads/", "/ad/", "advert",
                         "banner", "promo", "preroll", "vast", "ima3"]
        if adMarkers.contains(where: { lower.contains($0) }) { value -= 45 }
        if lower.contains("trailer") || lower.contains("preview") || lower.contains("sample") {
            value -= 15
        }
        if path.hasSuffix("index.m3u8") || path.contains("/index.m3u8") { value += 5 }
        if lower.contains("1080") || lower.contains("720") { value += 3 }
        return max(value, 0)
    }

    /// 从候选里挑最佳直链（同 URL 取最高分来源；并列时先出现者胜）。
    static func bestCandidate(_ candidates: [(url: String, source: String)]) -> (url: String, score: Int)? {
        var best: (url: String, score: Int)?
        var seen: [String: Int] = [:]
        for candidate in candidates {
            let value = score(candidateURL: candidate.url, source: candidate.source)
            guard value > 0 else { continue }
            if let previous = seen[candidate.url], previous >= value { continue }
            seen[candidate.url] = value
            if best == nil || value > best!.score {
                best = (candidate.url, value)
            }
        }
        return best
    }

    /// 播放头合并：调用方 headers 优先；缺 Referer 时补页面地址（防盗链），
    /// 缺 User-Agent 时补嗅探所用 UA（CDN 常按 UA 分流/校验）。
    static func mergedPlayHeaders(base: [String: String],
                                  pageURL: String?,
                                  userAgent: String) -> [String: String] {
        var headers = base
        func has(_ name: String) -> Bool {
            headers.keys.contains { $0.caseInsensitiveCompare(name) == .orderedSame }
        }
        if !has("Referer"), let pageURL, !pageURL.isEmpty {
            headers["Referer"] = pageURL
        }
        if !has("User-Agent"), !userAgent.isEmpty {
            headers["User-Agent"] = userAgent
        }
        return headers
    }

    /// 从 headers 里取 UA（大小写不敏感）。
    static func userAgent(in headers: [String: String]) -> String? {
        for (key, value) in headers where key.caseInsensitiveCompare("User-Agent") == .orderedSame {
            let trimmed = value.trimmingCharacters(in: .whitespaces)
            if !trimmed.isEmpty { return trimmed }
        }
        return nil
    }

    /// 通用分页 URL 启发式（无规则模板时）：优先改写既有页码段，
    /// 否则追加 ?page=N。站点规则千差万别，只做最常见三种形态。
    static func paginatedURL(_ urlString: String, page: Int) -> String {
        guard page > 1 else { return urlString }
        // /type/1-1.html、/vodtype/1-1.html → 页码在最后一个 -N
        if let range = urlString.range(of: #"-\d+(\.[a-zA-Z0-9]+)(\?|$)"#, options: .regularExpression) {
            let matched = String(urlString[range])
            let replaced = matched.replacingOccurrences(
                of: #"^-\d+"#, with: "-\(page)", options: .regularExpression)
            return urlString.replacingCharacters(in: range, with: replaced)
        }
        // /type/1/1.html → 末段纯数字文件名
        if let range = urlString.range(of: #"/\d+(\.[a-zA-Z0-9]+)(\?|$)"#, options: .regularExpression) {
            let matched = String(urlString[range])
            let replaced = matched.replacingOccurrences(
                of: #"^/\d+"#, with: "/\(page)", options: .regularExpression)
            return urlString.replacingCharacters(in: range, with: replaced)
        }
        if urlString.contains("?") {
            return urlString + "&page=\(page)"
        }
        return urlString + "?page=\(page)"
    }
}

// MARK: - ext 规则（JSON 子集 + drpy 常见字段）

/// WebView 源的 ext 规则。两种形态：
/// 1. JSON 对象（字段见下，全部可选；选择器语法 `css`、`css@attr`、
///    `css&&attr`（drpy 风格），`||` 分隔备选，attr 可为 Text/Html）；
/// 2. 非 JSON 文本 = 注入脚本：页面加载后在主框架执行，可 `return`
///    提取结果 JSON（同通用提取形状，或 CatVod {list:[...]}），或经
///    `window.webkit.messageHandlers.__mmBridge.postMessage({type:'extract',data:...})`
///    回传；无回传时回落通用 DOM 提取。
/// ext 为 http(s) URL 时由引擎先下载再按上述两种形态解析。
struct WebViewRule {
    var homeURL: String?
    /// 分类模板：{tid}/{pg} 或 drpy 的 fyclass/fypage。
    var categoryURLTemplate: String?
    /// 搜索模板：{wd}/{pg} 或 drpy 的 **（关键词）/fypage。
    var searchURLTemplate: String?
    /// 详情模板：{id} 或 drpy 的 fyid。
    var detailURLTemplate: String?
    var categories: [MediaCategory] = []
    var headers: [String: String] = [:]
    var userAgent: String?
    var script: String?

    // 列表选择器（home/category/search 共用；search 可单独覆盖）。
    var listSelector: String?
    var itemTitle: String?
    var itemLink: String?
    var itemPic: String?
    var itemRemarks: String?
    var searchListSelector: String?
    var searchItemTitle: String?
    var searchItemLink: String?
    var searchItemPic: String?
    var searchItemRemarks: String?
    var categorySelector: String?

    // 详情选择器。
    var detailTitle: String?
    var detailPic: String?
    var detailDesc: String?
    /// 线路容器选择器（每容器一条线）；为空则 episodeSelector 全局一条线。
    var lineSelector: String?
    var lineName: String?
    var episodeSelector: String?

    /// 解析 ext 原文。nil/空返回空规则（走通用提取）。
    static func parse(ext: String?) -> WebViewRule {
        var rule = WebViewRule()
        guard let ext else { return rule }
        let trimmed = ext.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return rule }
        guard trimmed.hasPrefix("{"),
              let data = trimmed.data(using: .utf8),
              let dict = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            // 非 JSON：整段当注入脚本。
            rule.script = trimmed
            return rule
        }
        func str(_ keys: [String]) -> String? {
            for key in keys {
                if let value = SubscriptionParser.stringValue(dict[key]) { return value }
            }
            return nil
        }
        rule.homeURL = str(["homeUrl", "homeURL", "host"])
        rule.categoryURLTemplate = str(["categoryUrl", "categoryURL", "url"])
        rule.searchURLTemplate = str(["searchUrl", "searchURL"])
        rule.detailURLTemplate = str(["detailUrl", "detailURL"])
        rule.userAgent = str(["ua", "UA", "userAgent"])
        rule.script = str(["script", "js"])
        rule.listSelector = str(["listSelector", "list"])
        rule.itemTitle = str(["itemTitle", "titleSelector"])
        rule.itemLink = str(["itemLink", "linkSelector"])
        rule.itemPic = str(["itemPic", "picSelector"])
        rule.itemRemarks = str(["itemRemarks", "remarksSelector"])
        rule.categorySelector = str(["categorySelector", "classSelector"])
        rule.detailTitle = str(["detailTitle"])
        rule.detailPic = str(["detailPic"])
        rule.detailDesc = str(["detailDesc"])
        rule.lineSelector = str(["lineSelector"])
        rule.lineName = str(["lineName"])
        rule.episodeSelector = str(["episodeSelector"])

        if let headers = dict["headers"] as? [String: Any] {
            for (key, value) in headers {
                if let text = SubscriptionParser.stringValue(value) {
                    rule.headers[key] = text
                }
            }
        }
        // 分类：categories/class 数组 [{id,name}] 或 [{type_id,type_name}]，
        // 或 drpy 的 class_name/class_url（& 分隔并行数组）。
        if let array = (dict["categories"] as? [[String: Any]]) ?? (dict["class"] as? [[String: Any]]) {
            rule.categories = array.compactMap { entry in
                guard let id = SubscriptionParser.stringValue(entry["id"] ?? entry["type_id"]),
                      let name = SubscriptionParser.stringValue(entry["name"] ?? entry["type_name"])
                else { return nil }
                return MediaCategory(id: id, name: name)
            }
        } else if let names = str(["class_name"]), let urls = str(["class_url"]) {
            let nameParts = names.components(separatedBy: "&")
            let urlParts = urls.components(separatedBy: "&")
            rule.categories = zip(nameParts, urlParts).map {
                MediaCategory(id: $0.1.trimmingCharacters(in: .whitespaces),
                              name: $0.0.trimmingCharacters(in: .whitespaces))
            }
        }
        // drpy 一级/搜索： "列表选择器;标题;图片;备注;链接"（字段可空）。
        if let primary = str(["一级"]) {
            applyDrpyList(primary, into: &rule, isSearch: false)
        }
        if let search = str(["搜索"]) {
            applyDrpyList(search, into: &rule, isSearch: true)
        }
        // drpy 二级： {title, img, desc, tabs, lists}。
        if let secondary = dict["二级"] as? [String: Any] {
            func s(_ key: String) -> String? { SubscriptionParser.stringValue(secondary[key]) }
            rule.detailTitle = rule.detailTitle ?? s("title")
            rule.detailPic = rule.detailPic ?? s("img")
            rule.detailDesc = rule.detailDesc ?? s("desc")
            rule.lineSelector = rule.lineSelector ?? s("tabs")
            rule.episodeSelector = rule.episodeSelector ?? s("lists")
        }
        return rule
    }

    private static func applyDrpyList(_ spec: String, into rule: inout WebViewRule, isSearch: Bool) {
        let parts = spec.components(separatedBy: ";")
            .map { $0.trimmingCharacters(in: .whitespaces) }
        func part(_ index: Int) -> String? {
            guard index < parts.count, !parts[index].isEmpty else { return nil }
            return parts[index]
        }
        if isSearch {
            rule.searchListSelector = part(0)
            rule.searchItemTitle = part(1)
            rule.searchItemPic = part(2)
            rule.searchItemRemarks = part(3)
            rule.searchItemLink = part(4)
        } else {
            rule.listSelector = rule.listSelector ?? part(0)
            rule.itemTitle = rule.itemTitle ?? part(1)
            rule.itemPic = rule.itemPic ?? part(2)
            rule.itemRemarks = rule.itemRemarks ?? part(3)
            rule.itemLink = rule.itemLink ?? part(4)
        }
    }

    /// 传给页面提取脚本的规则字典（只含选择器，mode 由引擎另加）。
    func extractionConfig(mode: String) -> [String: Any] {
        var cfg: [String: Any] = ["mode": mode]
        let isSearch = mode == "search"
        func put(_ key: String, _ value: String?) {
            if let value, !value.isEmpty { cfg[key] = value }
        }
        put("listSelector", isSearch ? (searchListSelector ?? listSelector) : listSelector)
        put("itemTitle", isSearch ? (searchItemTitle ?? itemTitle) : itemTitle)
        put("itemLink", isSearch ? (searchItemLink ?? itemLink) : itemLink)
        put("itemPic", isSearch ? (searchItemPic ?? itemPic) : itemPic)
        put("itemRemarks", isSearch ? (searchItemRemarks ?? itemRemarks) : itemRemarks)
        put("categorySelector", categorySelector)
        put("detailTitle", detailTitle)
        put("detailPic", detailPic)
        put("detailDesc", detailDesc)
        put("lineSelector", lineSelector)
        put("lineName", lineName)
        put("episodeSelector", episodeSelector)
        return cfg
    }

    // MARK: URL 模板展开（相对模板按 base 解析）

    func categoryURL(categoryId: String, page: Int, base: URL) -> URL? {
        if categoryId.hasPrefix("http://") || categoryId.hasPrefix("https://") {
            return URL(string: WebViewSniffLogic.paginatedURL(categoryId, page: page))
        }
        if let template = categoryURLTemplate {
            let expanded = template
                .replacingOccurrences(of: "{tid}", with: categoryId)
                .replacingOccurrences(of: "fyclass", with: categoryId)
                .replacingOccurrences(of: "{pg}", with: String(page))
                .replacingOccurrences(of: "fypage", with: String(page))
            return URL(string: expanded, relativeTo: base)?.absoluteURL
        }
        let joined = URL(string: categoryId, relativeTo: base)?.absoluteURL
        guard let joined else { return nil }
        return URL(string: WebViewSniffLogic.paginatedURL(joined.absoluteString, page: page))
    }

    func searchURL(keyword: String, page: Int, base: URL) -> URL? {
        guard let template = searchURLTemplate else { return nil }
        let encoded = keyword.addingPercentEncoding(
            withAllowedCharacters: .alphanumerics.union(CharacterSet(charactersIn: "-._~"))) ?? keyword
        let expanded = template
            .replacingOccurrences(of: "{wd}", with: encoded)
            .replacingOccurrences(of: "**", with: encoded)
            .replacingOccurrences(of: "{pg}", with: String(page))
            .replacingOccurrences(of: "fypage", with: String(page))
        return URL(string: expanded, relativeTo: base)?.absoluteURL
    }

    func detailURL(itemId: String, base: URL) -> URL? {
        if itemId.hasPrefix("http://") || itemId.hasPrefix("https://") {
            return URL(string: itemId)
        }
        if let template = detailURLTemplate {
            let expanded = template
                .replacingOccurrences(of: "{id}", with: itemId)
                .replacingOccurrences(of: "fyid", with: itemId)
            return URL(string: expanded, relativeTo: base)?.absoluteURL
        }
        return URL(string: itemId, relativeTo: base)?.absoluteURL
    }
}

// MARK: - 提取结果 → 模型

/// 页面提取脚本（或自定义脚本）回传 JSON 的映射。
/// 主形状：{categories:[{id,name}], items:[{id,title,pic,remarks,year}],
///          detail:{title,pic,desc}, lines:[{name,episodes:[{title,url}]}]}
/// 兼容 CatVod 列表形状：{list:[{vod_id,vod_name,vod_pic,vod_remarks}]}。
enum WebViewExtraction {

    static func parseRoot(_ json: String) throws -> [String: Any] {
        guard let data = json.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data) else {
            throw EngineError.parse("WebView 提取结果不是合法 JSON")
        }
        if let dict = object as? [String: Any] { return dict }
        if let array = object as? [[String: Any]] { return ["items": array] }
        throw EngineError.parse("WebView 提取结果结构不符合预期")
    }

    static func categories(from root: [String: Any]) -> [MediaCategory] {
        guard let array = root["categories"] as? [[String: Any]] else { return [] }
        var seen = Set<String>()
        return array.compactMap { entry in
            guard let id = SubscriptionParser.stringValue(entry["id"]),
                  let name = SubscriptionParser.stringValue(entry["name"]),
                  seen.insert(id).inserted else { return nil }
            return MediaCategory(id: id, name: name)
        }
    }

    static func items(from root: [String: Any]) -> [MediaItem] {
        if let array = root["items"] as? [[String: Any]] {
            var seen = Set<String>()
            return array.compactMap { entry in
                guard let id = SubscriptionParser.stringValue(entry["id"] ?? entry["url"]),
                      let title = SubscriptionParser.stringValue(entry["title"] ?? entry["name"]),
                      seen.insert(id).inserted else { return nil }
                return MediaItem(
                    id: id, title: title,
                    posterURL: SubscriptionParser.stringValue(entry["pic"] ?? entry["poster"]),
                    remarks: SubscriptionParser.stringValue(entry["remarks"]),
                    year: SubscriptionParser.stringValue(entry["year"]))
            }
        }
        // CatVod 形状兜底（自定义脚本直接回 spider 风格 list 时）。
        if let array = root["list"] as? [[String: Any]] {
            var seen = Set<String>()
            return array.compactMap { entry in
                guard let id = SubscriptionParser.stringValue(entry["vod_id"]),
                      let title = SubscriptionParser.stringValue(entry["vod_name"]),
                      seen.insert(id).inserted else { return nil }
                return MediaItem(
                    id: id, title: title,
                    posterURL: SubscriptionParser.stringValue(entry["vod_pic"]),
                    remarks: SubscriptionParser.stringValue(entry["vod_remarks"]),
                    year: SubscriptionParser.stringValue(entry["vod_year"]))
            }
        }
        return []
    }

    /// detail 映射。页面上没提取到集数时，用详情页本身作单集
    /// （很多站详情页即播放页，play() 再嗅探即可）。
    static func detail(from root: [String: Any],
                       fallbackId: String,
                       pageURL: String) -> MediaDetail {
        let detailDict = root["detail"] as? [String: Any] ?? [:]
        let title = SubscriptionParser.stringValue(detailDict["title"])
            ?? SubscriptionParser.stringValue(root["title"])
            ?? "未知标题"
        let item = MediaItem(
            id: fallbackId, title: title,
            posterURL: SubscriptionParser.stringValue(detailDict["pic"]),
            description: SubscriptionParser.stringValue(detailDict["desc"]))
        var lines: [PlayLine] = []
        if let array = root["lines"] as? [[String: Any]] {
            for (lineIndex, entry) in array.enumerated() {
                let name = SubscriptionParser.stringValue(entry["name"]) ?? "线路\(lineIndex + 1)"
                var seen = Set<String>()
                var episodes: [PlayEpisode] = []
                for ep in (entry["episodes"] as? [[String: Any]] ?? []) {
                    guard let url = SubscriptionParser.stringValue(ep["url"]),
                          seen.insert(url).inserted else { continue }
                    let epTitle = SubscriptionParser.stringValue(ep["title"])
                        ?? "第\(episodes.count + 1)集"
                    episodes.append(PlayEpisode(
                        id: "\(name)-\(episodes.count)", title: epTitle,
                        urlHint: url, flag: name))
                }
                if !episodes.isEmpty {
                    lines.append(PlayLine(id: name, name: name, episodes: episodes))
                }
            }
        }
        if lines.isEmpty {
            lines = [PlayLine(id: "线路1", name: "线路1", episodes: [
                PlayEpisode(id: "线路1-0", title: "正片", urlHint: pageURL, flag: "线路1"),
            ])]
        }
        return MediaDetail(item: item, lines: lines)
    }

    /// 提取是否为空（决定是否等 SPA 渲染后重试一次）。
    static func isEmpty(_ root: [String: Any]) -> Bool {
        items(from: root).isEmpty
            && categories(from: root).isEmpty
            && ((root["lines"] as? [[String: Any]])?.isEmpty ?? true)
    }
}

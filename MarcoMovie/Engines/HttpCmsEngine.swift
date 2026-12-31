import Foundation

/// HTTP T4 / MacCMS 风格 JSON 接口引擎（可运行实现）。
///
/// 接口约定（苹果 CMS `provide/vod` 一类接口的通行格式）：
/// - 首页：`{api}?ac=list`            → `{ class: [...], list: [...] }`
/// - 分类：`{api}?ac=detail&t={id}&pg={page}`（部分站点只认 `ac=list&t=`，自动容错重试）
/// - 搜索：`{api}?ac=detail&wd={keyword}&pg={page}`
/// - 详情：`{api}?ac=detail&ids={id}` → `list[0]` 含 `vod_play_from` / `vod_play_url`
/// - 播放：分集地址本身即 http(s) 直链，直接返回并带上 `config.headers`
///
/// `config.api` 可以自带 query（如 `.../vod/?token=xxx`），拼接时保留原有参数。
final class HttpCmsEngine: SourceEngine {
    let kind: SourceKind = .httpCms

    private let logTag = "CMS"

    func home(config: SourceConfig) async throws -> (categories: [MediaCategory], items: [MediaItem]) {
        let data = try await fetch(config: config, query: [("ac", "list")])
        SourceFilterDefinitionStore.shared.record(
            SourceFilterParser.parse(data: data), for: config)
        let result = try CmsParser.parseHome(data: data)
        AppLogger.shared.log(logTag, "home 源=\(config.name) 分类=\(result.categories.count) 条目=\(result.items.count)")
        if result.categories.isEmpty && result.items.isEmpty {
            throw EngineError.emptyResult("源「\(config.name)」首页没有返回分类和条目")
        }
        return result
    }

    var supportsRemoteFilter: Bool { true }

    func category(config: SourceConfig, categoryId: String, page: Int) async throws -> [MediaItem] {
        try await category(config: config, categoryId: categoryId,
                           page: page, extend: [:])
    }

    func category(config: SourceConfig, categoryId: String, page: Int,
                  extend: [String: String]) async throws -> [MediaItem] {
        let pg = max(page, 1)
        // 筛选条件作查询参数传给 CMS（class/area/year 等，
        // 安卓 remoteValues 同口径）；站点忽略时首页本地核对兜底。
        let ext = extend.sorted { $0.key < $1.key }
            .map { ($0.key, $0.value) }
        if SourceHealthTracker.shared.prefersCmsListAction(sourceId: config.id) {
            let data = try await fetch(config: config, query: [("ac", "list"), ("t", categoryId), ("pg", String(pg))] + ext)
            let items = try CmsParser.parseList(data: data)
            if !items.isEmpty || pg > 1 {
                AppLogger.shared.log(logTag, "category(ac=list直连) 源=\(config.name) t=\(categoryId) pg=\(pg) 条目=\(items.count)")
                return items
            }
            // 若该站点恢复支持 ac=detail，回退探测一次。
            if let detailData = try? await fetch(config: config, query: [("ac", "detail"), ("t", categoryId), ("pg", String(pg))] + ext),
               let detailItems = try? CmsParser.parseList(data: detailData),
               !detailItems.isEmpty {
                SourceHealthTracker.shared.markCmsListAction(sourceId: config.id, useList: false)
                return detailItems
            }
            return items
        }
        do {
            let data = try await fetch(config: config, query: [("ac", "detail"), ("t", categoryId), ("pg", String(pg))] + ext)
            let items = try CmsParser.parseList(data: data)
            if !items.isEmpty || pg > 1 {
                AppLogger.shared.log(logTag, "category 源=\(config.name) t=\(categoryId) pg=\(pg) 条目=\(items.count)")
                return items
            }
            // 第一页 ac=detail 无结果：可能是该站点分类只支持 ac=list，落到下面容错重试。
            AppLogger.shared.log(logTag, "category ac=detail 无结果，改用 ac=list 重试 t=\(categoryId)")
        } catch EngineError.parse(let message) {
            // ac=detail 返回了非预期内容（如错误页），同样改用 ac=list 重试。
            AppLogger.shared.log(logTag, "category ac=detail 解析失败（\(message)），改用 ac=list 重试 t=\(categoryId)")
        }
        let data = try await fetch(config: config, query: [("ac", "list"), ("t", categoryId), ("pg", String(pg))] + ext)
        let items = try CmsParser.parseList(data: data)
        if !items.isEmpty, extend.isEmpty {
            SourceHealthTracker.shared.markCmsListAction(sourceId: config.id, useList: true)
        }
        AppLogger.shared.log(logTag, "category(ac=list) 源=\(config.name) t=\(categoryId) pg=\(pg) 条目=\(items.count)")
        return items
    }

    func search(config: SourceConfig, keyword: String, page: Int) async throws -> [MediaItem] {
        let trimmed = keyword.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw EngineError.invalidConfig("搜索关键词为空")
        }
        let pg = max(page, 1)
        let data = try await fetch(config: config, query: [("ac", "detail"), ("wd", trimmed), ("pg", String(pg))])
        let items = try CmsParser.parseList(data: data)
        AppLogger.shared.log(logTag, "search 源=\(config.name) wd=\(trimmed) pg=\(pg) 条目=\(items.count)")
        return items
    }

    func detail(config: SourceConfig, itemId: String) async throws -> MediaDetail {
        let data = try await fetch(config: config, query: [("ac", "detail"), ("ids", itemId)])
        let detail = try CmsParser.parseDetail(data: data)
        let episodeCount = detail.lines.reduce(0) { $0 + $1.episodes.count }
        AppLogger.shared.log(logTag, "detail 源=\(config.name) ids=\(itemId) 线路=\(detail.lines.count) 分集=\(episodeCount)")
        return detail
    }

    func play(config: SourceConfig, episode: PlayEpisode) async throws -> PlayResult {
        var hint = episode.urlHint.trimmingCharacters(in: .whitespacesAndNewlines)
        // 容错：个别站点分集未被正确拆分，urlHint 仍是「标题$地址」形式，取 $ 后部分。
        if let dollar = hint.lastIndex(of: "$") {
            let tail = String(hint[hint.index(after: dollar)...]).trimmingCharacters(in: .whitespacesAndNewlines)
            if tail.hasPrefix("http://") || tail.hasPrefix("https://") {
                hint = tail
            }
        }
        guard hint.hasPrefix("http://") || hint.hasPrefix("https://"),
              let url = URL(string: hint) else {
            throw EngineError.invalidConfig("播放地址不是 http 直链：\(episode.urlHint)（该集可能需要解析/嗅探，HTTP CMS 引擎无法处理）")
        }
        let format: String?
        let lower = hint.lowercased()
        if lower.contains(".m3u8") {
            format = "m3u8"
        } else if lower.contains(".mp4") {
            format = "mp4"
        } else {
            format = nil
        }
        AppLogger.shared.log(logTag, "play 源=\(config.name) 集=\(episode.title) format=\(format ?? "未知") host=\(url.host ?? "-")")
        return PlayResult(url: hint, headers: config.headers, format: format)
    }

    // MARK: - 请求

    private func fetch(config: SourceConfig, query: [(String, String)]) async throws -> Data {
        let url = try Self.buildURL(api: config.api, query: query)
        AppLogger.shared.log(logTag, "请求 \(url.scheme ?? "")://\(url.host ?? "")\(url.path) query=\(query.map { "\($0.0)=\($0.1)" }.joined(separator: "&"))")
        do {
            return try await HTTPClient.shared.getData(url: url, headers: config.headers)
        } catch let error as EngineError {
            throw error
        } catch {
            throw EngineError.network(error.localizedDescription)
        }
    }

    /// 把 query 参数拼到 api 上，保留 api 自带的 query。
    static func buildURL(api: String, query: [(String, String)]) throws -> URL {
        let trimmed = api.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              var components = URLComponents(string: trimmed),
              components.scheme == "http" || components.scheme == "https",
              components.host != nil else {
            throw EngineError.invalidConfig("api 不是合法的 http(s) 地址（\(SensitiveDataRedactor.displayHost(for: api))）")
        }
        var items = components.queryItems ?? []
        // 同名参数以本次请求为准，避免 api 自带 ac 与请求 ac 冲突。
        let overridden = Set(query.map { $0.0 })
        items.removeAll { overridden.contains($0.name) }
        items.append(contentsOf: query.map { URLQueryItem(name: $0.0, value: $0.1) })
        components.queryItems = items
        guard let url = components.url else {
            throw EngineError.invalidConfig("api 拼接失败（\(SensitiveDataRedactor.displayHost(for: api))）")
        }
        return url
    }
}

// MARK: - 解析器

/// MacCMS / T4 JSON 解析器（纯函数，输入 Data 输出模型，便于单测）。
///
/// 容错原则：宁可少字段不可整页失败。
/// - `vod_id` / `type_id` 可能是 Int 也可能是 String，统一转 String。
/// - `list` / `class` 可能缺失，缺失按空数组处理。
/// - 可选字段为空字符串时按 nil 处理；`vod_content` 去 HTML 标签与常见实体。
/// - 海报可能是协议相对地址（`//cdn/...`），补 `https:`。
/// - 播放线路：`vod_play_from` 与 `vod_play_url` 按 `$$$` 分线路对应，
///   线路内按 `#` 分集，集内按首个 `$` 分「标题$地址」（无标题时自动编号）。
enum CmsParser {

    static func parseHome(data: Data) throws -> (categories: [MediaCategory], items: [MediaItem]) {
        let root = try jsonObject(data: data)
        let categories = parseCategories(root: root)
        let items = parseItems(root: root)
        return (categories: categories, items: items)
    }

    static func parseList(data: Data) throws -> [MediaItem] {
        let root = try jsonObject(data: data)
        return parseItems(root: root)
    }

    static func parseDetail(data: Data) throws -> MediaDetail {
        let root = try jsonObject(data: data)
        // 标准形态 list[0] 为详情；个别接口直接把条目字段放在根对象上。
        let dict: [String: Any]?
        if let first = listArray(root: root)?.first as? [String: Any] {
            dict = first
        } else if root["vod_id"] != nil {
            dict = root
        } else {
            dict = nil
        }
        guard let dict, let item = parseItem(dict: dict) else {
            throw EngineError.emptyResult("详情接口没有返回条目")
        }
        let lines = parsePlayLines(itemId: item.id, dict: dict)
        return MediaDetail(item: item, lines: lines)
    }

    // MARK: 内部解析

    private static func jsonObject(data: Data) throws -> [String: Any] {
        guard !data.isEmpty else {
            throw EngineError.parse("响应为空")
        }
        let object: Any
        do {
            object = try JSONSerialization.jsonObject(with: data)
        } catch {
            throw EngineError.parse("响应不是合法 JSON（\(data.count) 字节）")
        }
        if let dict = object as? [String: Any] {
            return dict
        }
        if let array = object as? [Any] {
            // 个别接口根节点直接是条目数组，包装成 list 形态统一处理。
            return ["list": array]
        }
        throw EngineError.parse("JSON 根节点不是对象或数组")
    }

    private static func listArray(root: [String: Any]) -> [Any]? {
        if let list = root["list"] as? [Any] {
            return list
        }
        if let data = root["data"] as? [Any] {
            return data
        }
        return nil
    }

    private static func parseCategories(root: [String: Any]) -> [MediaCategory] {
        let raw = (root["class"] as? [Any]) ?? (root["types"] as? [Any]) ?? []
        return raw.compactMap { element -> MediaCategory? in
            guard let dict = element as? [String: Any],
                  let id = stringValue(dict["type_id"]),
                  let name = stringValue(dict["type_name"]) else {
                return nil
            }
            return MediaCategory(id: id, name: name)
        }
    }

    private static func parseItems(root: [String: Any]) -> [MediaItem] {
        guard let list = listArray(root: root) else {
            return []
        }
        return list.compactMap { element in
            guard let dict = element as? [String: Any] else { return nil }
            return parseItem(dict: dict)
        }
    }

    private static func parseItem(dict: [String: Any]) -> MediaItem? {
        guard let id = stringValue(dict["vod_id"]),
              let title = stringValue(dict["vod_name"]) else {
            return nil
        }
        return MediaItem(
            id: id,
            title: title,
            posterURL: posterURL(stringValue(dict["vod_pic"])),
            remarks: stringValue(dict["vod_remarks"]),
            year: stringValue(dict["vod_year"]),
            area: stringValue(dict["vod_area"]),
            typeName: stringValue(dict["type_name"]),
            description: cleanedText(stringValue(dict["vod_content"]) ?? stringValue(dict["vod_blurb"])),
            rating: MediaItem.parseRating(
                stringValue(dict["vod_score"])
                    ?? stringValue(dict["vod_douban_score"]))
        )
    }

    private static func parsePlayLines(itemId: String, dict: [String: Any]) -> [PlayLine] {
        let fromRaw = stringValue(dict["vod_play_from"]) ?? ""
        let urlRaw = stringValue(dict["vod_play_url"]) ?? ""
        guard !urlRaw.isEmpty else { return [] }

        let names = fromRaw.components(separatedBy: "$$$")
        let groups = urlRaw.components(separatedBy: "$$$")

        var lines: [PlayLine] = []
        for (lineIndex, group) in groups.enumerated() {
            let name: String
            if lineIndex < names.count, let n = nonEmpty(names[lineIndex]) {
                name = n
            } else {
                name = "线路\(lineIndex + 1)"
            }
            var episodes: [PlayEpisode] = []
            for part in group.components(separatedBy: "#") {
                let segment = part.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !segment.isEmpty else { continue }
                let title: String
                let urlHint: String
                if let dollar = segment.firstIndex(of: "$") {
                    let rawTitle = String(segment[..<dollar]).trimmingCharacters(in: .whitespacesAndNewlines)
                    title = rawTitle.isEmpty ? "第\(episodes.count + 1)集" : rawTitle
                    urlHint = String(segment[segment.index(after: dollar)...])
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                } else {
                    title = "第\(episodes.count + 1)集"
                    urlHint = segment
                }
                guard !urlHint.isEmpty else { continue }
                episodes.append(PlayEpisode(
                    id: "\(itemId)-\(lineIndex)-\(episodes.count)",
                    title: title,
                    urlHint: urlHint,
                    flag: name
                ))
            }
            if !episodes.isEmpty {
                lines.append(PlayLine(id: "\(itemId)-line-\(lineIndex)", name: name, episodes: episodes))
            }
        }
        return lines
    }

    // MARK: 标量容错

    /// Int / String / Double 统一转非空字符串；Bool 与其它类型按缺失处理。
    private static func stringValue(_ value: Any?) -> String? {
        guard let value else { return nil }
        // 注意：不能用 `value is Bool` 判布尔——NSNumber(1) 桥接下也为真，
        // 会误杀 vod_id=1。用 CF 类型区分 JSON 的 true/false 与数字。
        if CFGetTypeID(value as CFTypeRef) == CFBooleanGetTypeID() {
            return nil
        }
        if let string = value as? String {
            return nonEmpty(string)
        }
        if let number = value as? NSNumber {
            return nonEmpty(number.stringValue)
        }
        return nil
    }

    private static func nonEmpty(_ string: String) -> String? {
        let trimmed = string.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    /// 海报地址归一化（模型层 posterURL 为 String）：协议相对补 https:，
    /// 非 http(s) 或无法构成 URL 的按缺失处理。
    private static func posterURL(_ raw: String?) -> String? {
        guard var raw else { return nil }
        if raw.hasPrefix("//") {
            raw = "https:" + raw
        }
        guard raw.hasPrefix("http://") || raw.hasPrefix("https://"),
              URL(string: raw) != nil else {
            return nil
        }
        return raw
    }

    private static let htmlTagRegex = try! NSRegularExpression(pattern: "<[^>]+>")

    /// 去掉 HTML 标签与常见实体，压缩连续空白。
    private static func cleanedText(_ raw: String?) -> String? {
        guard var text = raw else { return nil }
        if text.contains("<") {
            text = htmlTagRegex.stringByReplacingMatches(
                in: text,
                range: NSRange(text.startIndex..., in: text),
                withTemplate: " "
            )
        }
        if text.contains("&") {
            let entities: [(String, String)] = [
                ("&nbsp;", " "), ("&amp;", "&"), ("&lt;", "<"),
                ("&gt;", ">"), ("&quot;", "\""), ("&#39;", "'"),
            ]
            for (entity, replacement) in entities {
                text = text.replacingOccurrences(of: entity, with: replacement)
            }
        }
        let collapsed = text
            .components(separatedBy: .whitespacesAndNewlines)
            .filter { !$0.isEmpty }
            .joined(separator: " ")
        return nonEmpty(collapsed)
    }
}

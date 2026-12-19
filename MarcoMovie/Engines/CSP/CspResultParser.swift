import Foundation

/// CatVod Spider 返回 JSON → App 模型的解析器（CSP 线 C）。
///
/// Spider 各方法返回 JSON 字符串，字段语义与 JS spider 一致：
/// - home：`{"class":[{"type_id","type_name"}…], "list":[vod…], "filters":{…}}`
/// - category/search：`{"list":[vod…], "page","pagecount","total"}`
/// - detail：`{"list":[vod…]}`，vod 含 `vod_play_from`（`$$$` 分隔线路名）与
///   `vod_play_url`（`$$$` 分隔线路、`#` 分隔集、`$` 分隔集名与地址）
/// - play：`{"parse":0/1, "url":"…", "header":{…} 或 "header":"{…}"}`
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

    static func parseList(json: String) throws -> [MediaItem] {
        parseItems(try parseRoot(json))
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

    /// parse=1 表示 url 仍是待嗅探页面（需 WebView 线），此处明确报错不假装直链。
    static func parsePlay(json: String, episode: PlayEpisode) throws -> PlayResult {
        let root = try parseRoot(json)
        guard let url = stringValue(root["url"]), !url.isEmpty else {
            throw EngineError.emptyResult("CSP play 返回空 url")
        }
        let needsParse = (root["parse"] as? NSNumber)?.intValue == 1
            || stringValue(root["parse"]) == "1"
        if needsParse {
            throw EngineError.parse("CSP play 返回待嗅探地址（parse=1），需 WebView 嗅探线：\(url)")
        }
        var headers: [String: String] = [:]
        if let dict = root["header"] as? [String: Any] {
            for (key, value) in dict {
                if let text = stringValue(value) { headers[key] = text }
            }
        } else if let text = root["header"] as? String,
                  let data = text.data(using: .utf8),
                  let dict = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] {
            for (key, value) in dict {
                if let valueText = stringValue(value) { headers[key] = valueText }
            }
        }
        let format = url.lowercased().contains(".m3u8") ? "m3u8"
            : (url.lowercased().contains(".mp4") ? "mp4" : nil)
        let danmaku = stringValue(root["danmaku"])
        return PlayResult(url: url, headers: headers, format: format,
                          danmakuURL: (danmaku?.hasPrefix("http") == true) ? danmaku : nil)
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

    private static func parseItems(_ root: [String: Any]) -> [MediaItem] {
        guard let list = root["list"] as? [[String: Any]] else { return [] }
        return list.compactMap { vod in
            guard let id = stringValue(vod["vod_id"]), !id.isEmpty else { return nil }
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
            description: stringValue(vod["vod_content"]) ?? stringValue(vod["vod_blurb"]))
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

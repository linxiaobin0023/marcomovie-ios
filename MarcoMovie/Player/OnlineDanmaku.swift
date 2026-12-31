import CryptoKit
import Foundation

/// 在线弹幕（弹弹Play 开放弹幕网络）。
///
/// 官方 API 需开发者 AppId/AppSecret 签名（BYOK，设置页填写，加密落盘）：
/// - 搜索：GET /api/v2/search/episodes?anime=<片名>
/// - 弹幕：GET /api/v2/comment/{episodeId}?withRelated=true&chConvert=1
/// - 签名：X-AppId / X-Timestamp / X-Signature，
///   X-Signature = Base64(SHA256(AppId + Timestamp + Path + AppSecret))
/// 匹配流程：按片名搜索 → 按集数（从集名提取数字）选 episodeId →
/// 拉取 comments（p="时间,模式,颜色,userId"，m=文本）→ DanmakuItem 渲染。
enum DanDanPlayError: Error, LocalizedError {
    case notConfigured
    case noMatch(String)
    case http(Int, String)

    var errorDescription: String? {
        switch self {
        case .notConfigured:
            return "未配置弹弹Play AppId/AppSecret（设置 → 弹幕与字幕）"
        case .noMatch(let keyword):
            return "弹弹Play 未匹配到「\(keyword)」"
        case .http(let code, let body):
            return "弹弹Play HTTP \(code)：\(body.prefix(120))"
        }
    }
}

struct DanmakuSearchHit: Identifiable, Equatable {
    let id: Int              // episodeId
    let animeTitle: String
    let episodeTitle: String
    let episodeNumber: Int?
}

enum DanDanPlayService {
    static let baseURL = "https://api.dandanplay.net"

    static var isConfigured: Bool {
        let s = AppStore.shared.settings
        return !s.dandanplayAppId.trimmingCharacters(in: .whitespaces).isEmpty
            && !s.dandanplayAppSecret.trimmingCharacters(in: .whitespaces).isEmpty
    }

    /// 签名（纯函数，单测覆盖）。
    static func signature(appId: String, timestamp: Int, path: String, appSecret: String) -> String {
        let raw = "\(appId)\(timestamp)\(path)\(appSecret)"
        let digest = SHA256.hash(data: Data(raw.utf8))
        return Data(digest).base64EncodedString()
    }

    private static func signedHeaders(path: String) throws -> [String: String] {
        let s = AppStore.shared.settings
        let appId = s.dandanplayAppId.trimmingCharacters(in: .whitespaces)
        let secret = s.dandanplayAppSecret.trimmingCharacters(in: .whitespaces)
        guard !appId.isEmpty, !secret.isEmpty else { throw DanDanPlayError.notConfigured }
        let timestamp = Int(Date().timeIntervalSince1970)
        return [
            "X-AppId": appId,
            "X-Timestamp": String(timestamp),
            "X-Signature": signature(appId: appId, timestamp: timestamp, path: path, appSecret: secret),
            "Accept": "application/json",
        ]
    }

    private static func get(path: String, query: [URLQueryItem] = []) async throws -> Data {
        var components = URLComponents(string: baseURL + path)!
        if !query.isEmpty { components.queryItems = query }
        guard let url = components.url else { throw DanDanPlayError.http(0, "URL 构造失败") }
        do {
            return try await HTTPClient.shared.getData(url: url, headers: try signedHeaders(path: path))
        } catch let error as HTTPError {
            if case .httpStatus(let code, let body) = error {
                throw DanDanPlayError.http(code, body ?? "")
            }
            throw error
        }
    }

    /// 按片名搜索全部集（返回扁平命中列表，UI 供用户确认匹配）。
    static func searchEpisodes(keyword: String) async throws -> [DanmakuSearchHit] {
        let data = try await get(path: "/api/v2/search/episodes",
                                 query: [URLQueryItem(name: "anime", value: keyword)])
        return parseSearchResponse(data)
    }

    /// 解析搜索响应（纯函数，单测覆盖）。
    static func parseSearchResponse(_ data: Data) -> [DanmakuSearchHit] {
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let animes = obj["animes"] as? [[String: Any]] else { return [] }
        var hits: [DanmakuSearchHit] = []
        for anime in animes {
            let animeTitle = anime["animeTitle"] as? String ?? ""
            let episodes = anime["episodes"] as? [[String: Any]] ?? []
            for (index, ep) in episodes.enumerated() {
                guard let episodeId = ep["episodeId"] as? Int else { continue }
                let episodeTitle = ep["episodeTitle"] as? String ?? "第\(index + 1)集"
                hits.append(DanmakuSearchHit(
                    id: episodeId,
                    animeTitle: animeTitle,
                    episodeTitle: episodeTitle,
                    episodeNumber: episodeNumber(from: episodeTitle) ?? (index + 1)))
            }
        }
        return hits
    }

    /// 拉取一集弹幕并转 DanmakuItem（复用本地 JSON 解析）。
    static func fetchComments(episodeId: Int) async throws -> [DanmakuItem] {
        let data = try await get(
            path: "/api/v2/comment/\(episodeId)",
            query: [URLQueryItem(name: "withRelated", value: "true"),
                    URLQueryItem(name: "chConvert", value: "1")])
        return DanmakuParser.parseJSON(data)
    }

    /// 自动匹配：搜索后按集数选集（无集数取第一集），直接拉弹幕。
    static func autoLoad(keyword: String, episodeTitle: String) async throws -> (hit: DanmakuSearchHit, items: [DanmakuItem]) {
        let hits = try await searchEpisodes(keyword: keyword)
        guard let hit = pickHit(from: hits, episodeTitle: episodeTitle) else {
            throw DanDanPlayError.noMatch(keyword)
        }
        let items = try await fetchComments(episodeId: hit.id)
        return (hit, items)
    }

    /// 从命中列表按集数挑集：优先片名最短（更精确）且集数相等者。
    static func pickHit(from hits: [DanmakuSearchHit], episodeTitle: String) -> DanmakuSearchHit? {
        guard !hits.isEmpty else { return nil }
        if let number = episodeNumber(from: episodeTitle) {
            let matched = hits.filter { $0.episodeNumber == number }
            if let best = matched.min(by: { $0.animeTitle.count < $1.animeTitle.count }) {
                return best
            }
        }
        return hits.first
    }

    private static let episodeRegexes: [NSRegularExpression] = [
        #"第\s*(\d+)\s*[集话期]"#,
        #"(?i)ep(?:isode)?\.?\s*(\d+)"#,
        #"^(\d+)$"#,
    ].compactMap { try? NSRegularExpression(pattern: $0) }

    /// 从集名提取集数：「第7集」「EP07」「07」「第 12 话」等。
    static func episodeNumber(from title: String) -> Int? {
        let rangeAll = NSRange(title.startIndex..., in: title)
        for regex in episodeRegexes {
            if let match = regex.firstMatch(in: title, range: rangeAll),
               let range = Range(match.range(at: 1), in: title),
               let number = Int(title[range]) {
                return number
            }
        }
        return nil
    }
}

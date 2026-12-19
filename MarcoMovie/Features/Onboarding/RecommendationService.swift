import Foundation

/// 无源首页推荐榜单：TMDB（BYOK）优先，无 Key 用豆瓣/Bangumi 公开接口兜底。
/// 全部失败静默返回空，UI 隐藏榜单区，不打扰用户。
struct RecommendationItem: Identifiable, Equatable, Codable {
    var id: String
    var title: String
    var posterURL: String?
    var rating: Double?
    var year: String?
    var overview: String?
}

struct RecommendationSection: Identifiable, Codable {
    var id: String
    var title: String
    var items: [RecommendationItem]
}

enum RecommendationService {

    /// 同步读取 SWR 缓存（无源首页冷启动瞬间出图）。
    static func cachedSections() -> CacheLookup<[RecommendationSection]> {
        let key = TMDBService.isEnabled ? "tmdb_sections" : "fallback_sections"
        return LocalCache.shared.lookup(namespace: "recommendations", key: key, as: [RecommendationSection].self)
    }

    /// 拉全部榜单分区；优先命中 SWR 缓存，任一分区失败只丢该分区。
    static func fetchSections(forceRefresh: Bool = false) async -> [RecommendationSection] {
        let key = TMDBService.isEnabled ? "tmdb_sections" : "fallback_sections"
        if !forceRefresh, case .fresh(let cached) = cachedSections(), !cached.isEmpty {
            return cached
        }
        let fetched: [RecommendationSection]
        if TMDBService.isEnabled, let sections = await fetchTMDB(), !sections.isEmpty {
            fetched = sections
        } else {
            fetched = await fetchFallback()
        }
        if !fetched.isEmpty {
            LocalCache.shared.store(fetched, namespace: "recommendations", key: key, ttl: 1800, staleTTL: 86400 * 7)
        }
        return fetched
    }

    // MARK: - TMDB

    private static func fetchTMDB() async -> [RecommendationSection]? {
        let key = AppStore.shared.settings.tmdbAPIKey
            .trimmingCharacters(in: .whitespaces)
        guard !key.isEmpty else { return nil }
        let specs: [(id: String, title: String, path: String, query: [URLQueryItem])] = [
            ("today", "今日首推", "/trending/all/day", []),
            ("hot", "近期热门", "/trending/all/week", []),
            ("top", "高分", "/movie/top_rated", []),
            ("movie", "热门电影", "/movie/popular", []),
            ("tv", "热门剧集", "/tv/popular", []),
            ("anime", "热门动漫", "/discover/tv",
             [URLQueryItem(name: "with_genres", value: "16"),
              URLQueryItem(name: "sort_by", value: "popularity.desc")]),
            ("variety", "热门综艺", "/discover/tv",
             [URLQueryItem(name: "with_genres", value: "10764|10767"),
              URLQueryItem(name: "sort_by", value: "popularity.desc")]),
        ]
        var sections: [RecommendationSection] = []
        await withTaskGroup(of: (Int, RecommendationSection?).self) { group in
            for (index, spec) in specs.enumerated() {
                group.addTask {
                    let items = await tmdbList(path: spec.path, query: spec.query, key: key)
                    return (index, items.isEmpty ? nil
                            : RecommendationSection(id: spec.id, title: spec.title, items: items))
                }
            }
            var collected: [(Int, RecommendationSection)] = []
            for await (index, section) in group {
                if let section { collected.append((index, section)) }
            }
            sections = collected.sorted { $0.0 < $1.0 }.map { $0.1 }
        }
        return sections.isEmpty ? nil : sections
    }

    private static func tmdbList(path: String, query: [URLQueryItem],
                                 key: String) async -> [RecommendationItem] {
        var components = URLComponents(string: "https://api.themoviedb.org/3" + path)!
        var items = query + [
            URLQueryItem(name: "language", value: "zh-CN"),
            URLQueryItem(name: "page", value: "1"),
        ]
        let isBearer = key.hasPrefix("eyJ")
        if !isBearer { items.append(URLQueryItem(name: "api_key", value: key)) }
        components.queryItems = items
        guard let url = components.url else { return [] }
        var request = URLRequest(url: url)
        request.timeoutInterval = 10
        if isBearer { request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization") }
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        guard let (data, response) = try? await URLSession.shared.data(for: request),
              (response as? HTTPURLResponse)?.statusCode == 200,
              let decoded = try? JSONDecoder().decode(TMDBList.self, from: data)
        else { return [] }
        return decoded.results.prefix(18).compactMap { result in
            let title = result.title ?? result.name ?? ""
            guard !title.isEmpty else { return nil }
            return RecommendationItem(
                id: "tmdb-\(result.id)",
                title: title,
                posterURL: result.posterPath.map { "https://image.tmdb.org/t/p/w500" + $0 },
                rating: (result.voteAverage ?? 0) > 0 ? result.voteAverage : nil,
                year: String((result.releaseDate ?? result.firstAirDate ?? "").prefix(4)),
                overview: result.overview)
        }
    }

    private struct TMDBList: Decodable {
        var results: [Item]
        struct Item: Decodable {
            var id: Int
            var title: String?
            var name: String?
            var posterPath: String?
            var voteAverage: Double?
            var releaseDate: String?
            var firstAirDate: String?
            var overview: String?
            enum CodingKeys: String, CodingKey {
                case id, title, name, overview
                case posterPath = "poster_path"
                case voteAverage = "vote_average"
                case releaseDate = "release_date"
                case firstAirDate = "first_air_date"
            }
        }
    }

    // MARK: - 豆瓣 / Bangumi 兜底

    private static func fetchFallback() async -> [RecommendationSection] {
        let specs: [(id: String, title: String, type: String, tag: String)] = [
            ("today", "今日首推", "movie", "热门"),
            ("hot", "近期热门", "tv", "热门"),
            ("top", "高分", "movie", "高分"),
            ("movie", "热门电影", "movie", "最新"),
            ("tv", "热门剧集", "tv", "国产剧"),
            ("anime", "热门动漫", "tv", "动漫"),
            ("variety", "热门综艺", "tv", "综艺"),
        ]
        var sections: [RecommendationSection] = []
        await withTaskGroup(of: (Int, RecommendationSection?).self) { group in
            for (index, spec) in specs.enumerated() {
                group.addTask {
                    var items = await doubanList(type: spec.type, tag: spec.tag)
                    if items.isEmpty && spec.id == "anime" {
                        items = await bangumiAnime()
                    }
                    return (index, items.isEmpty ? nil
                            : RecommendationSection(id: spec.id, title: spec.title, items: items))
                }
            }
            var collected: [(Int, RecommendationSection)] = []
            for await (index, section) in group {
                if let section { collected.append((index, section)) }
            }
            sections = collected.sorted { $0.0 < $1.0 }.map { $0.1 }
        }
        if sections.isEmpty {
            AppLogger.shared.log("RECO", "榜单全部失败，静默隐藏")
        }
        return sections
    }

    private static func doubanList(type: String, tag: String) async -> [RecommendationItem] {
        var components = URLComponents(string: "https://movie.douban.com/j/search_subjects")!
        components.queryItems = [
            URLQueryItem(name: "type", value: type),
            URLQueryItem(name: "tag", value: tag),
            URLQueryItem(name: "sort", value: "recommend"),
            URLQueryItem(name: "page_limit", value: "18"),
            URLQueryItem(name: "page_start", value: "0"),
        ]
        guard let url = components.url else { return [] }
        var request = URLRequest(url: url)
        request.timeoutInterval = 10
        request.setValue("Mozilla/5.0 (iPhone; CPU iPhone OS 17_0 like Mac OS X) "
                         + "AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.0 Mobile/15E148 Safari/604.1",
                         forHTTPHeaderField: "User-Agent")
        request.setValue("https://movie.douban.com/", forHTTPHeaderField: "Referer")
        guard let (data, response) = try? await URLSession.shared.data(for: request),
              (response as? HTTPURLResponse)?.statusCode == 200,
              let decoded = try? JSONDecoder().decode(DoubanList.self, from: data)
        else { return [] }
        return decoded.subjects.compactMap { subject in
            guard !subject.title.isEmpty else { return nil }
            return RecommendationItem(
                id: "douban-\(subject.id)",
                title: subject.title,
                posterURL: subject.cover,
                rating: Double(subject.rate ?? ""),
                year: nil,
                overview: nil)
        }
    }

    private struct DoubanList: Decodable {
        var subjects: [Subject]
        struct Subject: Decodable {
            var id: String
            var title: String
            var cover: String?
            var rate: String?
        }
    }

    private static func bangumiAnime() async -> [RecommendationItem] {
        var components = URLComponents(string: "https://api.bgm.tv/v0/subjects")!
        components.queryItems = [
            URLQueryItem(name: "type", value: "2"),
            URLQueryItem(name: "sort", value: "rank"),
            URLQueryItem(name: "limit", value: "18"),
        ]
        guard let url = components.url else { return [] }
        var request = URLRequest(url: url)
        request.timeoutInterval = 10
        request.setValue("MarcoMovie/1.0 (iOS)", forHTTPHeaderField: "User-Agent")
        guard let (data, response) = try? await URLSession.shared.data(for: request),
              (response as? HTTPURLResponse)?.statusCode == 200,
              let decoded = try? JSONDecoder().decode(BangumiList.self, from: data)
        else { return [] }
        return decoded.data.compactMap { item in
            let title = (item.nameCN?.isEmpty == false ? item.nameCN : item.name) ?? ""
            guard !title.isEmpty else { return nil }
            return RecommendationItem(
                id: "bgm-\(item.id)",
                title: title,
                posterURL: item.images?.common ?? item.images?.medium,
                rating: item.rating?.score,
                year: String((item.date ?? "").prefix(4)),
                overview: item.summary)
        }
    }

    private struct BangumiList: Decodable {
        var data: [Item]
        struct Item: Decodable {
            var id: Int
            var name: String?
            var nameCN: String?
            var date: String?
            var summary: String?
            var images: Images?
            var rating: Rating?
            struct Images: Decodable { var common: String?; var medium: String? }
            struct Rating: Decodable { var score: Double? }
            enum CodingKeys: String, CodingKey {
                case id, name, date, summary, images, rating
                case nameCN = "name_cn"
            }
        }
    }
}

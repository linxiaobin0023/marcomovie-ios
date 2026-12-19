import Foundation

/// TMDB 元数据（海报/简介/评分）。API Key 由用户自填（BYOK，设置页），
/// 未填时完全不发请求。支持 v3 api_key 与 v4 Read Access Token（eyJ 开头走 Bearer）。
struct TMDBMetadata: Codable, Equatable {
    var title: String
    var overview: String
    var posterURL: String?
    var backdropURL: String?
    var rating: Double
    var voteCount: Int
    var releaseDate: String?
    var mediaType: String // movie / tv
}

enum TMDBService {
    private static let lock = NSLock()
    private static var misses: [String: TimeInterval] = [:]
    private static var inFlight: [String: Task<TMDBMetadata?, Never>] = [:]
    private static let missTTL: TimeInterval = 600 // 10 分钟负缓存

    private static let cleanRegexes: [NSRegularExpression] = {
        [
            "更新至.*$",
            "第\\d+集.*$",
            "\\[.*?\\]",
            "\\(\\d{4}\\)",
            "HD$|高清$|国语$|粤语$|中字$",
        ].compactMap { try? NSRegularExpression(pattern: $0) }
    }()

    static var isEnabled: Bool {
        !AppStore.shared.settings.tmdbAPIKey.trimmingCharacters(in: .whitespaces).isEmpty
    }

    /// 按标题（+年份）搜索，取最相关一条。带磁盘+内存缓存、负缓存与并发去重。
    static func search(title: String, year: String?) async -> TMDBMetadata? {
        let key = AppStore.shared.settings.tmdbAPIKey.trimmingCharacters(in: .whitespaces)
        guard !key.isEmpty else { return nil }
        let cleanTitle = clean(title)
        guard !cleanTitle.isEmpty else { return nil }
        let cacheKey = cleanTitle + "|" + (year ?? "")

        if let hit = LocalCache.shared.lookup(namespace: "tmdb", key: cacheKey, as: TMDBMetadata.self).value {
            return hit
        }

        let now = Date().timeIntervalSince1970
        lock.lock()
        if let missedAt = misses[cacheKey], now - missedAt < missTTL {
            lock.unlock()
            return nil
        }
        if let existing = inFlight[cacheKey] {
            lock.unlock()
            return await existing.value
        }
        let task = Task<TMDBMetadata?, Never> {
            await fetchRemote(cleanTitle: cleanTitle, year: year, key: key, cacheKey: cacheKey)
        }
        inFlight[cacheKey] = task
        lock.unlock()

        let result = await task.value
        lock.lock()
        if inFlight[cacheKey] == task { inFlight[cacheKey] = nil }
        if result == nil {
            if misses.count > 400 { misses.removeAll(keepingCapacity: true) }
            misses[cacheKey] = Date().timeIntervalSince1970
        }
        lock.unlock()
        return result
    }

    private static func fetchRemote(cleanTitle: String, year: String?, key: String, cacheKey: String) async -> TMDBMetadata? {
        var components = URLComponents(string: "https://api.themoviedb.org/3/search/multi")!
        var query = [
            URLQueryItem(name: "query", value: cleanTitle),
            URLQueryItem(name: "language", value: "zh-CN"),
            URLQueryItem(name: "include_adult", value: "false"),
        ]
        let isBearer = key.hasPrefix("eyJ")
        if !isBearer {
            query.append(URLQueryItem(name: "api_key", value: key))
        }
        components.queryItems = query
        guard let url = components.url else { return nil }

        var request = URLRequest(url: url)
        request.timeoutInterval = 8
        if isBearer {
            request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        }
        request.setValue("application/json", forHTTPHeaderField: "Accept")

        do {
            let (data, response) = try await URLSession.shared.data(for: request)
            guard let http = response as? HTTPURLResponse, http.statusCode == 200 else {
                AppLogger.shared.log("TMDB", "搜索失败 status=" + String((response as? HTTPURLResponse)?.statusCode ?? -1))
                return nil
            }
            let decoded = try JSONDecoder().decode(SearchResponse.self, from: data)
            let candidates = decoded.results.filter { $0.mediaType == "movie" || $0.mediaType == "tv" }
            guard let best = pickBest(candidates, title: cleanTitle, year: year) else { return nil }
            let metadata = TMDBMetadata(
                title: best.displayTitle,
                overview: best.overview ?? "",
                posterURL: best.posterPath.map { "https://image.tmdb.org/t/p/w500" + $0 },
                backdropURL: best.backdropPath.map { "https://image.tmdb.org/t/p/w780" + $0 },
                rating: best.voteAverage ?? 0,
                voteCount: best.voteCount ?? 0,
                releaseDate: best.releaseDate ?? best.firstAirDate,
                mediaType: best.mediaType
            )
            LocalCache.shared.store(metadata, namespace: "tmdb", key: cacheKey, ttl: 86400 * 7, staleTTL: 86400 * 30)
            AppLogger.shared.log("TMDB", "命中 " + cleanTitle + " -> " + metadata.title)
            return metadata
        } catch {
            AppLogger.shared.log("TMDB", "搜索异常: " + error.localizedDescription)
            return nil
        }
    }

    /// 去掉源站标题常见后缀（更新至X集/HD/国语等）再搜。
    static func clean(_ title: String) -> String {
        var s = title
        for regex in cleanRegexes {
            let range = NSRange(s.startIndex..., in: s)
            s = regex.stringByReplacingMatches(in: s, range: range, withTemplate: "")
        }
        return s.trimmingCharacters(in: .whitespaces)
    }

    private static func pickBest(_ candidates: [SearchResult],
                                 title: String, year: String?) -> SearchResult? {
        guard !candidates.isEmpty else { return nil }
        func score(_ r: SearchResult) -> Double {
            var s = (r.popularity ?? 0)
            if r.displayTitle == title { s += 1000 }
            if let year = year, !year.isEmpty,
               (r.releaseDate ?? r.firstAirDate ?? "").hasPrefix(year) {
                s += 500
            }
            if r.posterPath != nil { s += 10 }
            return s
        }
        return candidates.max { score($0) < score($1) }
    }

    private struct SearchResponse: Decodable {
        var results: [SearchResult]
    }

    private struct SearchResult: Decodable {
        var mediaType: String
        var title: String?
        var name: String?
        var overview: String?
        var posterPath: String?
        var backdropPath: String?
        var voteAverage: Double?
        var voteCount: Int?
        var releaseDate: String?
        var firstAirDate: String?
        var popularity: Double?

        var displayTitle: String { title ?? name ?? "" }

        enum CodingKeys: String, CodingKey {
            case mediaType = "media_type"
            case title, name, overview, popularity
            case posterPath = "poster_path"
            case backdropPath = "backdrop_path"
            case voteAverage = "vote_average"
            case voteCount = "vote_count"
            case releaseDate = "release_date"
            case firstAirDate = "first_air_date"
        }
    }
}

import Foundation
import SwiftUI

/// 豆瓣评分查询：subject_suggest 按标题找条目 -> subject_abstract 取 rate。
/// 与推荐榜单的豆瓣兜底同一公开接口面（带 Referer/UA），失败静默返回 nil，
/// UI 无数据不显示，绝不拿别的片的分数凑数：
/// - 标题须归一化后精确相等；
/// - 条目带年份时，候选年份必须一致，否则视为未找到；
/// - rate 为空（未上映/未开分）返回 nil。
/// 正结果持久化缓存（UserDefaults），负结果仅进程内缓存，避免反复打接口。
actor DoubanRatingService {
    static let shared = DoubanRatingService()

    private var cache: [String: Double] = [:]
    private var misses: Set<String> = []
    private var inFlight: [String: Task<Double?, Never>] = [:]
    private var loadedPersisted = false

    private static let persistKey = "mm.douban.ratings.v1"

    /// 查豆瓣分（0~10）；无数据/未开分/匹配不上返回 nil。
    func rating(title: String, year: String?) async -> Double? {
        loadPersistedIfNeeded()
        let key = Self.cacheKey(title: title, year: year)
        if let hit = cache[key] { return hit }
        if misses.contains(key) { return nil }
        if let task = inFlight[key] { return await task.value }
        let task = Task<Double?, Never> {
            await Self.fetch(title: title, year: year)
        }
        inFlight[key] = task
        let result = await task.value
        inFlight[key] = nil
        if let result {
            cache[key] = result
            persist()
        } else {
            misses.insert(key)
        }
        return result
    }

    private func loadPersistedIfNeeded() {
        guard !loadedPersisted else { return }
        loadedPersisted = true
        if let stored = UserDefaults.standard.dictionary(forKey: Self.persistKey) as? [String: Double] {
            cache = stored
        }
    }

    private func persist() {
        // 上限防膨胀：超 600 条只留最近写入的一半（字典无序，粗略截断即可）。
        if cache.count > 600 {
            cache = Dictionary(uniqueKeysWithValues: Array(cache.prefix(300)))
        }
        UserDefaults.standard.set(cache, forKey: Self.persistKey)
    }

    static func cacheKey(title: String, year: String?) -> String {
        "\(normalize(title))|\(yearPrefix(year) ?? "")"
    }

    /// 标题归一化：去空白/标点差异、全角转半角、小写。
    static func normalize(_ title: String) -> String {
        let folded = title.applyingTransform(.fullwidthToHalfwidth, reverse: false) ?? title
        return folded.lowercased().unicodeScalars
            .filter { CharacterSet.alphanumerics.contains($0) }
            .map(String.init).joined()
    }

    static func yearPrefix(_ year: String?) -> String? {
        guard let year else { return nil }
        let digits = String(year.prefix(4))
        return digits.count == 4 && digits.allSatisfy(\.isNumber) ? digits : nil
    }

    // MARK: - 网络

    struct SuggestItem: Decodable {
        var id: String
        var title: String
        var year: String?
    }

    private struct Abstract: Decodable {
        var subject: Subject?
        struct Subject: Decodable { var rate: String? }
    }

    private static func fetch(title: String, year: String?) async -> Double? {
        // 先原标题，找不到再试去季数后缀（如「某某 第二季」->「某某」）。
        for query in queryVariants(title) {
            guard let candidates = await suggest(query) else { continue }
            guard let match = pick(candidates, title: query, year: year) else { continue }
            if let rate = await abstractRate(id: match.id) { return rate }
            // 匹配上了但未开分：不再换变体乱找。
            return nil
        }
        return nil
    }

    static func queryVariants(_ title: String) -> [String] {
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        var variants = [trimmed]
        let patterns = [#"\s*第[一二三四五六七八九十0-9]+季.*$"#,
                        #"\s*[Ss]eason\s*[0-9]+.*$"#,
                        #"\s*（[^）]*）\s*$"#,
                        #"\s*\([^)]*\)\s*$"#]
        for pattern in patterns {
            if let regex = try? NSRegularExpression(pattern: pattern),
               let match = regex.firstMatch(in: trimmed,
                                            range: NSRange(trimmed.startIndex..., in: trimmed)),
               match.range.location > 0,
               let range = Range(match.range, in: trimmed) {
                let stripped = String(trimmed[..<range.lowerBound])
                    .trimmingCharacters(in: .whitespaces)
                if !stripped.isEmpty, !variants.contains(stripped) {
                    variants.append(stripped)
                }
            }
        }
        return variants
    }

    /// 候选挑选：标题精确相等；带年份时年份必须一致。
    static func pick(_ candidates: [SuggestItem], title: String, year: String?) -> SuggestItem? {
        let wanted = normalize(title)
        let exact = candidates.filter { normalize($0.title) == wanted }
        guard !exact.isEmpty else { return nil }
        if let year = yearPrefix(year) {
            return exact.first { yearPrefix($0.year) == year }
        }
        return exact.first
    }

    private static func request(_ url: URL) -> URLRequest {
        var request = URLRequest(url: url)
        request.timeoutInterval = 8
        request.setValue("Mozilla/5.0 (iPhone; CPU iPhone OS 17_0 like Mac OS X) "
                         + "AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.0 Mobile/15E148 Safari/604.1",
                         forHTTPHeaderField: "User-Agent")
        request.setValue("https://movie.douban.com/", forHTTPHeaderField: "Referer")
        return request
    }

    private static func suggest(_ query: String) async -> [SuggestItem]? {
        var components = URLComponents(string: "https://movie.douban.com/j/subject_suggest")!
        components.queryItems = [URLQueryItem(name: "q", value: query)]
        guard let url = components.url,
              let (data, response) = try? await URLSession.shared.data(for: request(url)),
              (response as? HTTPURLResponse)?.statusCode == 200,
              let decoded = try? JSONDecoder().decode([SuggestItem].self, from: data)
        else { return nil }
        return decoded
    }

    private static func abstractRate(id: String) async -> Double? {
        var components = URLComponents(string: "https://movie.douban.com/j/subject_abstract")!
        components.queryItems = [URLQueryItem(name: "subject_id", value: id)]
        guard let url = components.url,
              let (data, response) = try? await URLSession.shared.data(for: request(url)),
              (response as? HTTPURLResponse)?.statusCode == 200,
              let decoded = try? JSONDecoder().decode(Abstract.self, from: data),
              let rate = Double(decoded.subject?.rate ?? ""), rate > 0, rate <= 10
        else { return nil }
        return rate
    }
}

/// 豆瓣分徽章：异步查分，有分才显示（无数据不占位、不闪烁布局）。
/// compact=true 用于海报卡角标；false 用于详情/Hero 大徽章。
struct DoubanRatingBadge: View {
    let title: String
    var year: String? = nil
    var compact: Bool = false

    @State private var rating: Double? = nil

    var body: some View {
        // ZStack 恒在层级中（空 Group 的 .task 不触发，查分永远不启动）；
        // 无分时高度 0 不占位，有分淡入。
        ZStack(alignment: .leading) {
            if let rating {
                HStack(spacing: compact ? 3 : 5) {
                    Text("豆瓣")
                        .font(.system(size: compact ? 10 : 12, weight: .bold))
                    Text(String(format: "%.1f", rating))
                        .font(.system(size: compact ? 11.5 : 14, weight: .heavy))
                        .monospacedDigit()
                }
                .foregroundColor(.white)
                .padding(.horizontal, compact ? 7 : 10)
                .frame(height: compact ? 20 : 26)
                .background(Color(red: 0.0, green: 0.62, blue: 0.28).opacity(0.92),
                            in: Capsule())
                .transition(.opacity)
            }
        }
        .frame(height: rating == nil ? 0 : (compact ? 20 : 26))
        .animation(MMDesign.Motion.fade, value: rating)
        .task(id: "\(title)|\(year ?? "")") {
            rating = await DoubanRatingService.shared.rating(title: title, year: year)
        }
        .accessibilityLabel(rating.map { "豆瓣评分 \(String(format: "%.1f", $0))" } ?? "")
    }
}

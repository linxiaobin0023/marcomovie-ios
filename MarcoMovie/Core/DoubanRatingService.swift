import Foundation
import SwiftUI

/// 豆瓣评分查询：subject_suggest 按标题找条目 -> subject_abstract 取 rate。
///
/// 性能升级：
/// 1. 独立低优先级 URLSession + 最大并发上限 2（不挤占海报图 6 连接池，避免触发豆瓣限流）；
/// 2. 支持 Task 取消：卡片滚出视口立即退队或中止网络请求；
/// 3. 后台防抖落盘到独立缓存文件（不再每命中一条就重写整份 UserDefaults）；
/// 4. 预编译静态正则 + 同步快查接口供徽章首帧零闪烁显示。
actor DoubanRatingService {
    static let shared = DoubanRatingService()

    private var cache: [String: Double] = [:]
    private var misses: [String: TimeInterval] = [:]
    private var inFlight: [String: Task<Double?, Never>] = [:]
    private var loadedPersisted = false
    private var persistTask: Task<Void, Never>?

    // 异步并发闸门（同时最多 2 个豆瓣查询在途）
    private var activeCount = 0
    private let maxConcurrent = 2
    private var waiters: [(id: UUID, cont: CheckedContinuation<Bool, Never>)] = []

    private static let persistKey = "mm.douban.ratings.v1"
    private static let missTTL: TimeInterval = 3600

    private static let session: URLSession = {
        let cfg = URLSessionConfiguration.default
        cfg.httpMaximumConnectionsPerHost = 2
        cfg.timeoutIntervalForRequest = 6
        cfg.timeoutIntervalForResource = 12
        return URLSession(configuration: cfg)
    }()

    private static let variantRegexes: [NSRegularExpression] = {
        [
            #"\s*第[一二三四五六七八九十0-9]+季.*$"#,
            #"\s*[Ss]eason\s*[0-9]+.*$"#,
            #"\s*（[^）]*）\s*$"#,
            #"\s*\([^)]*\)\s*$"#,
        ].compactMap { try? NSRegularExpression(pattern: $0) }
    }()

    // 进程内同步快读表（用于徽章初始化零延迟命中，无需等 actor 调度）
    private static let fastLock = NSLock()
    private static var fastCache: [String: Double] = [:]

    static func cachedRatingSync(title: String, year: String?) -> Double? {
        cachedRatingSync(forKey: cacheKey(title: title, year: year))
    }

    static func cachedRatingSync(forKey key: String) -> Double? {
        fastLock.lock()
        defer { fastLock.unlock() }
        return fastCache[key]
    }

    /// 后台预热已落盘的豆瓣评分表到内存快查表，避免首次滑动卡片逐个冷 miss。
    func prewarmFromDisk() {
        loadPersistedIfNeeded()
    }

    func rating(title: String, year: String?) async -> Double? {
        loadPersistedIfNeeded()
        let key = Self.cacheKey(title: title, year: year)
        if let hit = cache[key] { return hit }
        let now = Date().timeIntervalSince1970
        if let missedAt = misses[key], now - missedAt < Self.missTTL { return nil }
        if let task = inFlight[key] { return await task.value }
        if Task.isCancelled { return nil }

        guard await acquireSlot() else { return nil }
        if Task.isCancelled {
            releaseSlot()
            return nil
        }

        // 排队获得槽位后再复查一次缓存（可能刚被同片请求填充）
        if let hit = cache[key] {
            releaseSlot()
            return hit
        }

        let task = Task<Double?, Never> {
            await Self.fetch(title: title, year: year)
        }
        inFlight[key] = task

        let result = await withTaskCancellationHandler {
            await task.value
        } onCancel: {
            task.cancel()
        }

        releaseSlot()
        inFlight[key] = nil

        if Task.isCancelled && result == nil {
            return nil
        }
        if let result {
            cache[key] = result
            Self.fastLock.lock()
            Self.fastCache[key] = result
            Self.fastLock.unlock()
            schedulePersist()
        } else {
            misses[key] = Date().timeIntervalSince1970
        }
        return result
    }

    private func acquireSlot() async -> Bool {
        if activeCount < maxConcurrent {
            activeCount += 1
            return true
        }
        let waiterId = UUID()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { cont in
                waiters.append((waiterId, cont))
            }
        } onCancel: {
            Task { await self.cancelWaiter(id: waiterId) }
        }
    }

    private func cancelWaiter(id: UUID) {
        if let idx = waiters.firstIndex(where: { $0.id == id }) {
            let entry = waiters.remove(at: idx)
            entry.cont.resume(returning: false)
        }
    }

    private func releaseSlot() {
        if !waiters.isEmpty {
            let next = waiters.removeFirst()
            next.cont.resume(returning: true)
        } else {
            activeCount = max(0, activeCount - 1)
        }
    }

    private func loadPersistedIfNeeded() {
        guard !loadedPersisted else { return }
        loadedPersisted = true
        if let diskMap = LocalCache.shared.lookup(namespace: "douban", key: "ratings_v1", as: [String: Double].self).value {
            cache = diskMap
        } else if let stored = UserDefaults.standard.dictionary(forKey: Self.persistKey) as? [String: Double] {
            cache = stored
            schedulePersist()
        }
        Self.fastLock.lock()
        Self.fastCache = cache
        Self.fastLock.unlock()
    }

    private func schedulePersist() {
        persistTask?.cancel()
        persistTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 3_000_000_000)
            guard !Task.isCancelled, let self else { return }
            await self.flushPersist()
        }
    }

    private func flushPersist() {
        if cache.count > 800 {
            cache = Dictionary(uniqueKeysWithValues: Array(cache.prefix(500)))
        }
        LocalCache.shared.store(cache, namespace: "douban", key: "ratings_v1", ttl: 86400 * 30, staleTTL: 86400 * 90)
    }

    static func cacheKey(title: String, year: String?) -> String {
        "\(normalize(title))|\(yearPrefix(year) ?? "")"
    }

    /// 零 ICU 快速归一化：全角 ASCII 直接映射为半角、大写转小写、仅留字母数字标量（比 applyingTransform 快 ~20x）。
    static func normalize(_ title: String) -> String {
        var result = String.UnicodeScalarView()
        result.reserveCapacity(title.unicodeScalars.count)
        for scalar in title.unicodeScalars {
            let v = scalar.value
            let mapped: UnicodeScalar
            if v >= 0xFF01 && v <= 0xFF5E, let half = UnicodeScalar(v - 0xFEE0) {
                mapped = half
            } else if v == 0x3000 {
                continue
            } else {
                mapped = scalar
            }
            let mv = mapped.value
            if mv >= 0x41 && mv <= 0x5A, let lower = UnicodeScalar(mv + 32) {
                result.append(lower)
            } else if (mv >= 0x61 && mv <= 0x7A) || (mv >= 0x30 && mv <= 0x39) {
                result.append(mapped)
            } else if mv > 0x7F, CharacterSet.alphanumerics.contains(mapped) {
                if mapped.properties.isUppercase {
                    for ls in String(mapped).lowercased().unicodeScalars {
                        result.append(ls)
                    }
                } else {
                    result.append(mapped)
                }
            }
        }
        return String(result)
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
        for query in queryVariants(title) {
            if Task.isCancelled { return nil }
            guard let candidates = await suggest(query) else { continue }
            guard let match = pick(candidates, title: query, year: year) else { continue }
            if Task.isCancelled { return nil }
            if let rate = await abstractRate(id: match.id) { return rate }
            return nil
        }
        return nil
    }

    static func queryVariants(_ title: String) -> [String] {
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        var variants = [trimmed]
        let fullRange = NSRange(trimmed.startIndex..., in: trimmed)
        for regex in variantRegexes {
            if let match = regex.firstMatch(in: trimmed, range: fullRange),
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
        request.timeoutInterval = 6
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
              let (data, response) = try? await session.data(for: request(url)),
              (response as? HTTPURLResponse)?.statusCode == 200,
              let decoded = try? JSONDecoder().decode([SuggestItem].self, from: data)
        else { return nil }
        return decoded
    }

    private static func abstractRate(id: String) async -> Double? {
        var components = URLComponents(string: "https://movie.douban.com/j/subject_abstract")!
        components.queryItems = [URLQueryItem(name: "subject_id", value: id)]
        guard let url = components.url,
              let (data, response) = try? await session.data(for: request(url)),
              (response as? HTTPURLResponse)?.statusCode == 200,
              let decoded = try? JSONDecoder().decode(Abstract.self, from: data),
              let rate = Double(decoded.subject?.rate ?? ""), rate > 0, rate <= 10
        else { return nil }
        return rate
    }
}

/// 豆瓣分徽章：init 一次性预计算归一化键 + body 单次快查（消除滚动期每屏 48 次主线程 ICU 变换）。
struct DoubanRatingBadge: View {
    let title: String
    let year: String?
    let compact: Bool
    private let cacheKey: String

    @State private var rating: Double? = nil

    init(title: String, year: String? = nil, compact: Bool = false) {
        self.title = title
        self.year = year
        self.compact = compact
        self.cacheKey = DoubanRatingService.cacheKey(title: title, year: year)
    }

    var body: some View {
        let displayed = rating ?? DoubanRatingService.cachedRatingSync(forKey: cacheKey)
        ZStack(alignment: .leading) {
            if let value = displayed {
                HStack(spacing: compact ? 3 : 5) {
                    Text("豆瓣")
                        .font(.system(size: compact ? 10 : 12, weight: .bold))
                    Text(String(format: "%.1f", value))
                        .font(.system(size: compact ? 11.5 : 14, weight: .heavy))
                        .monospacedDigit()
                }
                .foregroundColor(.white)
                .padding(.horizontal, compact ? 7 : 10)
                .frame(height: compact ? 20 : 26)
                .background(Color(red: 0.0, green: 0.62, blue: 0.28).opacity(0.92),
                            in: Capsule())
            }
        }
        .frame(height: displayed == nil ? 0 : (compact ? 20 : 26))
        .task(id: cacheKey) {
            if let syncHit = DoubanRatingService.cachedRatingSync(forKey: cacheKey) {
                rating = syncHit
                return
            }
            // 快速滑动防抖：仅当卡片停留在可视区 160ms 后才发低优先级查询。
            if compact {
                try? await Task.sleep(nanoseconds: 160_000_000)
                guard !Task.isCancelled else { return }
            }
            let fetched = await DoubanRatingService.shared.rating(title: title, year: year)
            guard !Task.isCancelled else { return }
            rating = fetched
        }
        .accessibilityLabel(displayed.map { "豆瓣评分 \(String(format: "%.1f", $0))" } ?? "")
    }
}

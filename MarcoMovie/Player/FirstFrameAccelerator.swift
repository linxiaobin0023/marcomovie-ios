import CryptoKit
import Foundation
import Network

/// 首帧加速策略（第一批+第二批，2026-12-22）：
/// 源站 TTFB 占首帧 60-90%，杠杆是把「首试」提前（预解析/预缓冲/预热）
/// 或并行竞速，而不是引擎参数。所有激进动作受蜂窝策略门控：
/// 蜂窝/低数据模式默认不竞速、不双线预拉、不预热（设置可放开）。
enum FirstFramePolicy {
    /// 冷点播主线解析超过该时长未回，启动备选线竞速（hedged request）。
    static let hedgeDelay: TimeInterval = 3.0
    /// 小窗加载无进展超过该时长，后台竞速备选线（不等看门狗预算）。
    static let noProgressRaceDelay: TimeInterval = 3.0
    /// 预解析与起播重叠时点播路径最多等探针的宽限（超时先起播原始 URL）。
    static let resolveGrace: TimeInterval = 0.4
    /// 解析持久缓存 TTL：签名直链可能过期，15 分钟内复播免解析。
    static let persistentCacheTTL: TimeInterval = 15 * 60

    /// 纯逻辑：当前网络是否允许激进加速（竞速/双线/预热）。
    static func allowsAggressive(enabled: Bool,
                                 allowOnCellular: Bool,
                                 isExpensiveOrConstrained: Bool) -> Bool {
        guard enabled else { return false }
        if isExpensiveOrConstrained && !allowOnCellular { return false }
        return true
    }

    /// 纯逻辑：是否允许跑竞速备选线。线路由系统自动选择时
    /// （默认首线/偏好线/历史线/自动换线）不跑备选竞速，避免
    /// 自动选线后又叠加一条备选拉流重复抢带宽；只有用户手动
    /// 选过线路后，冷点播/无进展才允许备选线竞速。
    static func allowsAlternateRace(lineChosenByUser: Bool,
                                    isAutoLineFailover: Bool) -> Bool {
        lineChosenByUser && !isAutoLineFailover
    }

    static func allowsAggressive(settings: AppSettings = AppStore.shared.settings) -> Bool {
        allowsAggressive(enabled: settings.firstFrameRaceEnabled,
                         allowOnCellular: settings.firstFrameRaceOnCellular,
                         isExpensiveOrConstrained: NetworkPathGate.shared.isExpensiveOrConstrained)
    }
}

/// 网络路径门：NWPathMonitor 常驻监听，蜂窝/热点/低数据模式判定。
/// 路径未知（刚启动未回调）按非蜂窝处理，避免冷启动误关加速。
final class NetworkPathGate {
    static let shared = NetworkPathGate()
    private let lock = NSLock()
    private var expensiveOrConstrained = false
    private let monitor = NWPathMonitor()
    private let queue = DispatchQueue(label: "app.marcomovie.network-path", qos: .utility)

    private init() {
        monitor.pathUpdateHandler = { [weak self] path in
            guard let self else { return }
            let value = path.isExpensive || path.isConstrained
            self.lock.withLock { self.expensiveOrConstrained = value }
        }
        monitor.start(queue: queue)
    }

    var isExpensiveOrConstrained: Bool {
        lock.withLock { expensiveOrConstrained }
    }
}

/// 解析结果持久缓存：play 直链落盘（Caches），重启/复播免解析省 1-3s。
/// 安全边界：含 Cookie/Authorization 头、磁力、本机代理（夸克 Java 分片
/// 代理端口每次可能变）一律不落盘；key 只存 SHA256，不存集入参原文。
enum PersistentPlayCache {
    private struct Entry: Codable {
        var result: PlayResult
        var at: Date
    }

    private static let lock = NSLock()
    private static var loaded = false
    private static var entries: [String: Entry] = [:]
    private static let maxEntries = 128
    private static var saveScheduled = false

    static func cacheKey(sourceId: UUID, lineName: String, episode: PlayEpisode) -> String {
        let raw = "\(sourceId.uuidString)|\(lineName)|\(episode.id)|\(episode.urlHint)|\(episode.flag ?? "")"
        let digest = SHA256.hash(data: Data(raw.utf8))
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    /// 纯逻辑：该结果是否可安全落盘。
    static func isCacheable(_ result: PlayResult) -> Bool {
        guard let url = URL(string: result.url),
              let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              let host = url.host?.lowercased(), !host.isEmpty,
              host != "127.0.0.1", host != "localhost", host != "::1" else {
            return false
        }
        let hasSecret = result.headers.keys.contains {
            let lower = $0.lowercased()
            return lower == "cookie" || lower == "authorization"
        }
        return !hasSecret
    }

    static func isFresh(at: Date, now: Date = Date(),
                        ttl: TimeInterval = FirstFramePolicy.persistentCacheTTL) -> Bool {
        now.timeIntervalSince(at) < ttl && now.timeIntervalSince(at) >= 0
    }

    static func get(_ key: String) -> PlayResult? {
        lock.withLock {
            loadIfNeededLocked()
            guard let entry = entries[key] else { return nil }
            guard isFresh(at: entry.at) else {
                entries.removeValue(forKey: key)
                scheduleSaveLocked()
                return nil
            }
            return entry.result
        }
    }

    static func put(_ key: String, result: PlayResult) {
        guard isCacheable(result) else { return }
        lock.withLock {
            loadIfNeededLocked()
            if entries.count >= maxEntries, entries[key] == nil {
                // 淘汰最旧一半，避免全清丢失热条目。
                let sorted = entries.sorted { $0.value.at < $1.value.at }
                for (k, _) in sorted.prefix(maxEntries / 2) { entries.removeValue(forKey: k) }
            }
            entries[key] = Entry(result: result, at: Date())
            scheduleSaveLocked()
        }
    }

    static func invalidate(_ key: String) {
        lock.withLock {
            loadIfNeededLocked()
            if entries.removeValue(forKey: key) != nil { scheduleSaveLocked() }
        }
    }

    static func resetForTests() {
        lock.withLock {
            entries.removeAll()
            loaded = true
            try? FileManager.default.removeItem(at: fileURL)
        }
    }

    private static var fileURL: URL {
        let dir = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first!
        return dir.appendingPathComponent("firstframe-play-cache-v1.json")
    }

    private static func loadIfNeededLocked() {
        guard !loaded else { return }
        loaded = true
        guard let data = try? Data(contentsOf: fileURL),
              let decoded = try? JSONDecoder().decode([String: Entry].self, from: data) else {
            return
        }
        entries = decoded.filter { isFresh(at: $0.value.at) && isCacheable($0.value.result) }
    }

    private static func scheduleSaveLocked() {
        guard !saveScheduled else { return }
        saveScheduled = true
        let snapshot = entries
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 0.5) {
            lock.withLock { saveScheduled = false }
            guard let data = try? JSONEncoder().encode(snapshot) else { return }
            try? data.write(to: fileURL, options: .atomic)
        }
    }
}

/// 连接预热：对线路 host 发 Range 0-1 探针触发 DNS/TCP/TLS 与源站变热，
/// 收到响应头即取消（零媒体流量）。同 host 60s 内去重，最多并发 2。
enum ConnectionWarmer {
    private static let lock = NSLock()
    private static var warmedAt: [String: Date] = [:]
    private static var inFlight = 0
    private static let maxConcurrent = 2
    private static let dedupWindow: TimeInterval = 60

    static func warm(urlString: String, headers: [String: String] = [:]) {
        guard FirstFramePolicy.allowsAggressive(),
              PlayURLPreResolver.shouldPreResolve(urlString: urlString),
              let url = URL(string: urlString),
              let host = url.host?.lowercased() else { return }
        let shouldStart: Bool = lock.withLock {
            if let at = warmedAt[host], Date().timeIntervalSince(at) < dedupWindow {
                return false
            }
            guard inFlight < maxConcurrent else { return false }
            warmedAt[host] = Date()
            inFlight += 1
            return true
        }
        guard shouldStart else { return }
        Task.detached(priority: .utility) {
            defer { lock.withLock { inFlight -= 1 } }
            var req = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData,
                                 timeoutInterval: 3)
            req.httpMethod = "GET"
            req.setValue("bytes=0-1", forHTTPHeaderField: "Range")
            for (k, v) in headers { req.setValue(v, forHTTPHeaderField: k) }
            let cfg = URLSessionConfiguration.ephemeral
            cfg.timeoutIntervalForRequest = 3
            cfg.httpShouldSetCookies = false
            let session = URLSession(configuration: cfg)
            // 只等响应头：data(for:) 会下完 2 字节即返回，Range 被忽略时
            // 靠 delegate 截停不现实，这里用 bytes 流读首块后取消。
            do {
                let (_, response) = try await session.bytes(for: req)
                _ = response
            } catch {
                // 预热失败静默：真实点播走正常链路报错。
            }
            session.invalidateAndCancel()
            AppLogger.shared.log("PLAYER", "连接预热完成 host=\(host)")
        }
    }

    static func resetForTests() {
        lock.withLock {
            warmedAt.removeAll()
            inFlight = 0
        }
    }
}

/// 双线竞速（hedged request）：主线立即解析，超过 hedgeDelay 未回或
/// 主线失败时启动备选线，先成功者胜出、输家取消。限 2 条不打爆源站。
/// 双失败抛主线错误（保留缺 Cookie/隔离等判定语义）。
enum LineRace {
    struct Outcome {
        var result: PlayResult
        var usedAlternate: Bool
    }

    static func race(primary: @escaping () async throws -> PlayResult,
                     alternate: (() async throws -> PlayResult)?,
                     hedgeDelay: TimeInterval = FirstFramePolicy.hedgeDelay) async throws -> Outcome {
        guard let alternate else {
            return Outcome(result: try await primary(), usedAlternate: false)
        }
        // 备选只允许真正启动一次（主线快失败补跑与对冲延迟任务互斥）。
        final class ClaimBox { let lock = NSLock(); var claimed = false
            func claim() -> Bool { lock.withLock { if claimed { return false }; claimed = true; return true } } }
        let claim = ClaimBox()
        let runAlternate: () async -> (Bool, Result<PlayResult, Error>) = {
            guard claim.claim() else { return (true, .failure(CancellationError())) }
            do { return (true, .success(try await alternate())) }
            catch { return (true, .failure(error)) }
        }
        return try await withThrowingTaskGroup(of: (Bool, Result<PlayResult, Error>).self) { group in
            group.addTask {
                do { return (false, .success(try await primary())) }
                catch { return (false, .failure(error)) }
            }
            group.addTask {
                // 对冲延迟：主线在窗口内成功则备选永不启动，零额外请求。
                try? await Task.sleep(nanoseconds: UInt64(hedgeDelay * 1_000_000_000))
                if Task.isCancelled { return (true, .failure(CancellationError())) }
                return await runAlternate()
            }
            var primaryError: Error?
            var alternateStarted = false
            while let (isAlternate, outcome) = try await group.next() {
                switch outcome {
                case .success(let result):
                    group.cancelAll()
                    if isAlternate {
                        AppLogger.shared.log("PLAYER", "双线竞速备选线胜出（主线 >\(hedgeDelay)s 未回）")
                    }
                    return Outcome(result: result, usedAlternate: isAlternate)
                case .failure(let error):
                    if isAlternate {
                        if error is CancellationError, primaryError == nil {
                            continue
                        }
                        // 备选也失败：抛主线错误保判定语义。
                        group.cancelAll()
                        throw primaryError ?? error
                    }
                    primaryError = error
                    if !alternateStarted {
                        // 主线快速失败不等对冲延迟：取消延迟任务并立即启动备选。
                        // task group 无单独取消句柄，用新任务补跑备选，
                        // 延迟任务醒来后结果被 group 丢弃（已 return）。
                        alternateStarted = true
                        group.addTask { await runAlternate() }
                    }
                }
            }
            throw primaryError ?? CancellationError()
        }
    }
}

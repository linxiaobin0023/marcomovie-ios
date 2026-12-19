import CryptoKit
import Foundation

/// 统一二级缓存查询结果（Stale-While-Revalidate）。
enum CacheLookup<T> {
    /// 未过期：可直接使用，无需立即请求网络。
    case fresh(T)
    /// 已过软 TTL 但仍在陈旧可用窗口内：先瞬时渲染，同时后台静默刷新。
    case stale(T)
    /// 未命中或已彻底过期。
    case miss

    var value: T? {
        switch self {
        case .fresh(let v), .stale(let v): return v
        case .miss: return nil
        }
    }
}

/// 轻量二级 SWR 缓存（L1 内存 LRU + L2 磁盘异步快照），零第三方依赖。
///
/// 适用场景：首页列表、分类列表、视频详情、推荐榜单、网盘目录/直链、百度 yunData。
/// 写盘全部落在低优先级后台串行队列，绝不阻塞调用线程或主线程。
final class LocalCache {
    static let shared = LocalCache()

    private final class MemoryBox: NSObject {
        let value: Any
        let storedAt: TimeInterval
        let ttl: TimeInterval
        let staleTTL: TimeInterval

        init(value: Any, storedAt: TimeInterval, ttl: TimeInterval, staleTTL: TimeInterval) {
            self.value = value
            self.storedAt = storedAt
            self.ttl = ttl
            self.staleTTL = staleTTL
        }
    }

    private struct DiskEnvelope<T: Codable>: Codable {
        let storedAt: TimeInterval
        let ttl: TimeInterval
        let staleTTL: TimeInterval
        let payload: T
    }

    private let memory = NSCache<NSString, MemoryBox>()
    private let diskQueue = DispatchQueue(label: "app.marcomovie.localcache.disk", qos: .utility)
    private let rootURL: URL
    private let encoder = JSONEncoder()
    private let decoder = JSONDecoder()

    private init() {
        memory.countLimit = 400
        let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first!
        rootURL = caches.appendingPathComponent("BingTVCache", isDirectory: true)
        try? FileManager.default.createDirectory(at: rootURL, withIntermediateDirectories: true)
    }

    /// 同步查询（优先 L1 内存，未命中时可选读 L2 磁盘快照；磁盘读单文件 < 1ms）。
    func lookup<T: Codable>(namespace: String, key: String, as type: T.Type, readDisk: Bool = true) -> CacheLookup<T> {
        let composite = "\(namespace)::\(key)" as NSString
        let now = Date().timeIntervalSince1970
        if let box = memory.object(forKey: composite), let typed = box.value as? T {
            let age = now - box.storedAt
            if age <= box.ttl { return .fresh(typed) }
            if age <= box.staleTTL { return .stale(typed) }
            memory.removeObject(forKey: composite)
        }
        guard readDisk else { return .miss }
        let file = fileURL(namespace: namespace, key: key)
        guard let data = try? Data(contentsOf: file),
              let env = try? decoder.decode(DiskEnvelope<T>.self, from: data) else {
            return .miss
        }
        let age = now - env.storedAt
        guard age <= env.staleTTL else {
            diskQueue.async { try? FileManager.default.removeItem(at: file) }
            return .miss
        }
        memory.setObject(
            MemoryBox(value: env.payload, storedAt: env.storedAt, ttl: env.ttl, staleTTL: env.staleTTL),
            forKey: composite
        )
        return age <= env.ttl ? .fresh(env.payload) : .stale(env.payload)
    }

    /// 写入内存（即时）并异步写入磁盘（可选仅内存）。
    func store<T: Codable>(_ value: T,
                           namespace: String,
                           key: String,
                           ttl: TimeInterval,
                           staleTTL: TimeInterval? = nil,
                           persistToDisk: Bool = true) {
        let now = Date().timeIntervalSince1970
        let effectiveStale = max(staleTTL ?? (ttl * 6), ttl)
        let composite = "\(namespace)::\(key)" as NSString
        memory.setObject(
            MemoryBox(value: value, storedAt: now, ttl: ttl, staleTTL: effectiveStale),
            forKey: composite
        )
        guard persistToDisk else { return }
        let env = DiskEnvelope(storedAt: now, ttl: ttl, staleTTL: effectiveStale, payload: value)
        let file = fileURL(namespace: namespace, key: key)
        diskQueue.async { [weak self] in
            guard let self else { return }
            let dir = file.deletingLastPathComponent()
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            if let data = try? self.encoder.encode(env) {
                try? data.write(to: file, options: .atomic)
            }
        }
    }

    func remove(namespace: String, key: String) {
        memory.removeObject(forKey: "\(namespace)::\(key)" as NSString)
        let file = fileURL(namespace: namespace, key: key)
        diskQueue.async { try? FileManager.default.removeItem(at: file) }
    }

    func clearNamespace(_ namespace: String) {
        memory.removeAllObjects()
        let dir = rootURL.appendingPathComponent(namespace, isDirectory: true)
        diskQueue.async { try? FileManager.default.removeItem(at: dir) }
    }

    private func fileURL(namespace: String, key: String) -> URL {
        let digest = SHA256.hash(data: Data(key.utf8))
        let hex = digest.map { String(format: "%02x", $0) }.joined()
        return rootURL
            .appendingPathComponent(namespace, isDirectory: true)
            .appendingPathComponent("\(hex).json")
    }
}

/// 源健康度与能力记忆（搜索智能分层排序 + CMS `ac=list` 能力缓存 + 最快解析器记忆）。
final class SourceHealthTracker {
    static let shared = SourceHealthTracker()

    struct Metrics: Codable {
        var ewmaMs: Double = 1200
        var successes: Int = 0
        var failures: Int = 0
        var lastUpdated: TimeInterval = 0
        var cmsUseListAction: Bool = false
    }

    private let lock = NSLock()
    private var table: [String: Metrics] = [:]
    private var fastestParsers: [String: String] = [:]
    private let fileURL: URL
    private let persistQueue = DispatchQueue(label: "app.marcomovie.health.persist", qos: .utility)
    private var persistWork: DispatchWorkItem?

    private struct Snapshot: Codable {
        var table: [String: Metrics]
        var fastestParsers: [String: String]
    }

    private init() {
        let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first!
        let dir = caches.appendingPathComponent("BingTVCache", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        fileURL = dir.appendingPathComponent("source_health.json")
        if let data = try? Data(contentsOf: fileURL),
           let snap = try? JSONDecoder().decode(Snapshot.self, from: data) {
            table = snap.table
            fastestParsers = snap.fastestParsers
        }
    }

    func record(sourceId: UUID, elapsedMs: Double, succeeded: Bool) {
        let key = sourceId.uuidString
        lock.lock()
        var m = table[key] ?? Metrics()
        let clamped = min(max(elapsedMs, 10), 30_000)
        if m.successes + m.failures == 0 {
            m.ewmaMs = clamped
        } else {
            m.ewmaMs = m.ewmaMs * 0.65 + clamped * 0.35
        }
        if succeeded {
            m.successes += 1
        } else {
            m.failures += 1
        }
        m.lastUpdated = Date().timeIntervalSince1970
        table[key] = m
        lock.unlock()
        schedulePersist()
    }

    /// 越小越优先调度：成功高、耗时低、非阻塞引擎排前面。
    func searchPriorityScore(for source: SourceConfig) -> Double {
        let baseByKind: Double
        switch source.kind {
        case .httpCms: baseByKind = 0
        case .quickJS: baseByKind = 150
        case .nodeDrpy: baseByKind = 300
        case .python: baseByKind = 500
        case .cspJar: baseByKind = 700
        case .webView: baseByKind = 1400
        }
        lock.lock()
        let m = table[source.id.uuidString]
        lock.unlock()
        guard let m else { return baseByKind + 600 }
        let total = Double(m.successes + m.failures)
        let failPenalty = total > 0 ? (Double(m.failures) / total) * 4000 : 0
        return baseByKind + m.ewmaMs + failPenalty
    }

    func prefersCmsListAction(sourceId: UUID) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return table[sourceId.uuidString]?.cmsUseListAction ?? false
    }

    func markCmsListAction(sourceId: UUID, useList: Bool) {
        let key = sourceId.uuidString
        lock.lock()
        var m = table[key] ?? Metrics()
        if m.cmsUseListAction == useList {
            lock.unlock()
            return
        }
        m.cmsUseListAction = useList
        table[key] = m
        lock.unlock()
        schedulePersist()
    }

    func preferredParserURL(for host: String) -> String? {
        lock.lock()
        defer { lock.unlock() }
        return fastestParsers[host.lowercased()]
    }

    func recordPreferredParser(host: String, parserURL: String) {
        let k = host.lowercased()
        guard !k.isEmpty else { return }
        lock.lock()
        if fastestParsers[k] == parserURL {
            lock.unlock()
            return
        }
        fastestParsers[k] = parserURL
        if fastestParsers.count > 200 {
            fastestParsers.removeValue(forKey: fastestParsers.keys.first!)
        }
        lock.unlock()
        schedulePersist()
    }

    private func schedulePersist() {
        persistQueue.async { [weak self] in
            guard let self else { return }
            self.persistWork?.cancel()
            let work = DispatchWorkItem { [weak self] in
                guard let self else { return }
                self.lock.lock()
                let snap = Snapshot(table: self.table, fastestParsers: self.fastestParsers)
                self.lock.unlock()
                if let data = try? JSONEncoder().encode(snap) {
                    try? data.write(to: self.fileURL, options: .atomic)
                }
            }
            self.persistWork = work
            self.persistQueue.asyncAfter(deadline: .now() + 2.0, execute: work)
        }
    }
}

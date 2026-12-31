import Foundation
import Network
import UIKit

// MARK: - HLS 本地并发分片预拉代理（127.0.0.1 回环）
//
// 解决实测痛点：
// - mpv 底层 FFmpeg hls 解复用器一次只顺序下载 1 个分片（且自定义 io_open 下禁用 http_multiple）；
// - 海外 4K 线路（如 4K海外-官方C）单连接吞吐仅 ~0.40 MB/s，贴着码率上限导致播中频繁缓冲。
//
// 原理（双引擎透明通吃：AVPlayer / mpv）：
// 1. 改写远端 VOD `.m3u8` 的分片 URI 指向 `http://127.0.0.1:<port>/hls/<sid>/seg/<idx>.ts`；
// 2. 收到 playlist 后按 `startAt` 定位起播分片，播放器请求分片 `N` 时后台 3 路并发预拉 `N+1..N+3`
//    （共最多 4 并发），命中 32MB 全局 LRU 环缓后实现 0ms 本机回环返回；
// 3. 完整支持主/子播放列表、AES-128 `#EXT-X-KEY`、fMP4 `#EXT-X-MAP`、`#EXT-X-BYTERANGE`（含 PNG 伪装分片）；
// 4. 稳定与可回退优先：
//    - 设置页一键开关 `hlsPrefetchEnabled`（关闭即 0 介入直连原地址）；
//    - 直播流（无 `#EXT-X-ENDLIST` 且非 VOD）自动退化单连接透传、不缓存 playlist；
//    - 非 `#EXTM3U` 响应（如伪装 `.m3u8` 实为 MP4）自动 302 交还真实直链；
//    - 遇 403/429/503 限流立即对该 host 熔断 10 分钟退回单连接按需拉取；
//    - 切集/Seek/离页/内存告警立刻取消在途任务并释放缓存，NWListener 异常后自动重建。

/// 纯值类型 M3U8 解析与改写器（无网络/IO 依赖，可直接离线单测）。
enum HLSPlaylistRewriter {
    struct ByteRange: Equatable {
        let offset: Int64
        let length: Int64
    }

    struct SegmentEntry: Equatable {
        let index: Int
        let playlistId: Int
        let url: URL
        let duration: Double
        let startTime: Double
        let byteRange: ByteRange?
    }

    struct PlaylistEntry: Equatable {
        let index: Int
        let url: URL
    }

    struct ResourceEntry: Equatable {
        let index: Int
        let url: URL
        let byteRange: ByteRange?
    }

    struct RewriteResult: Equatable {
        let rewrittenContent: String
        let isMaster: Bool
        let isVOD: Bool
        let segments: [SegmentEntry]
        let subPlaylists: [PlaylistEntry]
        let resources: [ResourceEntry]

        /// 根据续播秒数定位起播分片下标（0-based，基于 `#EXTINF` 累加时长）。
        func segmentIndex(forStartAt seconds: Double) -> Int {
            guard !segments.isEmpty else { return 0 }
            guard seconds > 0.5 else { return segments[0].index }
            for seg in segments {
                if seconds < seg.startTime + seg.duration {
                    return seg.index
                }
            }
            return segments.last?.index ?? segments[0].index
        }
    }

    /// 识别是否是合法 M3U8 文本（允许前置 UTF-8 BOM 与空行）。
    static func isValidM3U8(_ text: String) -> Bool {
        let trimmed = text
            .replacingOccurrences(of: "\u{FEFF}", with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.hasPrefix("#EXTM3U")
    }

    /// 解析并改写 M3U8，保留原标签语义，把分片/子列表/密钥与 Init Map 指向本机代理路径。
    static func parseAndRewrite(
        content: String,
        baseURL: URL,
        sessionPrefix: String,
        playlistId: Int = 0,
        segmentStartIndex: Int = 0,
        playlistStartIndex: Int = 0,
        resourceStartIndex: Int = 0
    ) -> RewriteResult {
        let normalized = content
            .replacingOccurrences(of: "\u{FEFF}", with: "")
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
        let lines = normalized.components(separatedBy: "\n")

        var isMaster = false
        var hasEndList = false
        var isVODType = false
        for raw in lines {
            let line = raw.trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("#EXT-X-STREAM-INF:") || line.hasPrefix("#EXT-X-MEDIA:") {
                isMaster = true
            } else if line == "#EXT-X-ENDLIST" {
                hasEndList = true
            } else if line.uppercased().hasPrefix("#EXT-X-PLAYLIST-TYPE:VOD") {
                isVODType = true
            }
        }
        let isVOD = !isMaster && (hasEndList || isVODType)

        var outLines: [String] = []
        outLines.reserveCapacity(lines.count)
        var segments: [SegmentEntry] = []
        var subPlaylists: [PlaylistEntry] = []
        var resources: [ResourceEntry] = []

        var nextSegIdx = segmentStartIndex
        var nextPlIdx = playlistStartIndex
        var nextResIdx = resourceStartIndex

        var pendingDuration: Double = 0
        var elapsedTime: Double = 0
        var pendingByteRangeSpec: String? = nil
        var runningOffsetByURL: [String: Int64] = [:]
        var expectingVariantURI = false

        for rawLine in lines {
            let trimmed = rawLine.trimmingCharacters(in: .whitespaces)
            if trimmed.isEmpty {
                continue
            }

            if trimmed.hasPrefix("#") {
                if trimmed.hasPrefix("#EXT-X-STREAM-INF") {
                    expectingVariantURI = true
                    outLines.append(trimmed)
                    continue
                }
                if trimmed.hasPrefix("#EXTINF:") {
                    let body = trimmed.dropFirst("#EXTINF:".count)
                    let durPart = body.split(separator: ",", maxSplits: 1).first.map(String.init) ?? ""
                    pendingDuration = max(Double(durPart.trimmingCharacters(in: .whitespaces)) ?? 0, 0)
                    outLines.append(trimmed)
                    continue
                }
                if trimmed.hasPrefix("#EXT-X-BYTERANGE:") {
                    // 由代理按字节区间拉取并切片输出为干净分片，改写后的 m3u8 去掉该标签避免二次切片。
                    pendingByteRangeSpec = String(trimmed.dropFirst("#EXT-X-BYTERANGE:".count))
                        .trimmingCharacters(in: .whitespaces)
                    continue
                }
                if trimmed.hasPrefix("#EXT-X-MEDIA:") || trimmed.hasPrefix("#EXT-X-I-FRAME-STREAM-INF:") {
                    let rewritten = rewriteURIAttribute(in: trimmed, baseURL: baseURL) { absURL in
                        let idx = nextPlIdx
                        nextPlIdx += 1
                        subPlaylists.append(PlaylistEntry(index: idx, url: absURL))
                        return "\(sessionPrefix)/pl/\(idx).m3u8"
                    }
                    outLines.append(rewritten)
                    continue
                }
                if trimmed.hasPrefix("#EXT-X-KEY:") {
                    let rewritten = rewriteURIAttribute(in: trimmed, baseURL: baseURL) { absURL in
                        let idx = nextResIdx
                        nextResIdx += 1
                        resources.append(ResourceEntry(index: idx, url: absURL, byteRange: nil))
                        return "\(sessionPrefix)/res/\(idx)"
                    }
                    outLines.append(rewritten)
                    continue
                }
                if trimmed.hasPrefix("#EXT-X-MAP:") {
                    let mapByteRange = extractAttribute(named: "BYTERANGE", from: trimmed)
                        .flatMap { parseByteRange($0, previousOffset: 0) }
                    var rewritten = rewriteURIAttribute(in: trimmed, baseURL: baseURL) { absURL in
                        let idx = nextResIdx
                        nextResIdx += 1
                        resources.append(ResourceEntry(index: idx, url: absURL, byteRange: mapByteRange))
                        return "\(sessionPrefix)/res/\(idx)"
                    }
                    if mapByteRange != nil {
                        rewritten = stripAttribute(named: "BYTERANGE", from: rewritten)
                    }
                    outLines.append(rewritten)
                    continue
                }

                outLines.append(trimmed)
                continue
            }

            // 非注释行：URL（子播放列表或媒体分片）
            guard let resolvedURL = URL(string: trimmed, relativeTo: baseURL)?.absoluteURL else {
                expectingVariantURI = false
                pendingByteRangeSpec = nil
                outLines.append(trimmed)
                continue
            }

            if expectingVariantURI || isMaster {
                expectingVariantURI = false
                let idx = nextPlIdx
                nextPlIdx += 1
                subPlaylists.append(PlaylistEntry(index: idx, url: resolvedURL))
                outLines.append("\(sessionPrefix)/pl/\(idx).m3u8")
            } else {
                let absKey = resolvedURL.absoluteString
                var parsedRange: ByteRange? = nil
                if let spec = pendingByteRangeSpec {
                    let prev = runningOffsetByURL[absKey] ?? 0
                    if let r = parseByteRange(spec, previousOffset: prev) {
                        parsedRange = r
                        runningOffsetByURL[absKey] = r.offset + r.length
                    }
                }
                let idx = nextSegIdx
                nextSegIdx += 1
                segments.append(SegmentEntry(
                    index: idx,
                    playlistId: playlistId,
                    url: resolvedURL,
                    duration: pendingDuration,
                    startTime: elapsedTime,
                    byteRange: parsedRange
                ))
                elapsedTime += pendingDuration
                pendingDuration = 0
                pendingByteRangeSpec = nil
                // 使用干净的 .ts 扩展名，兼顾 AVPlayer / FFmpeg 对伪装 .png 分片的兼容性；
                // fMP4 分片保留 .m4s / .mp4 扩展名以便识别。
                let ext = preferredSegmentExtension(for: resolvedURL)
                outLines.append("\(sessionPrefix)/seg/\(idx).\(ext)")
            }
        }

        return RewriteResult(
            rewrittenContent: outLines.joined(separator: "\n") + "\n",
            isMaster: isMaster,
            isVOD: isVOD,
            segments: segments,
            subPlaylists: subPlaylists,
            resources: resources
        )
    }

    static func parseByteRange(_ spec: String, previousOffset: Int64) -> ByteRange? {
        let parts = spec.split(separator: "@", maxSplits: 1)
        guard let lenStr = parts.first, let length = Int64(lenStr), length > 0 else { return nil }
        let offset: Int64
        if parts.count == 2, let explicit = Int64(parts[1]), explicit >= 0 {
            offset = explicit
        } else {
            offset = max(previousOffset, 0)
        }
        return ByteRange(offset: offset, length: length)
    }

    private static func preferredSegmentExtension(for url: URL) -> String {
        switch url.pathExtension.lowercased() {
        case "m4s": return "m4s"
        case "mp4", "m4v": return "mp4"
        case "aac": return "aac"
        default: return "ts"
        }
    }

    private static let uriAttrRegex = try! NSRegularExpression(pattern: #"URI="([^"]+)""#)

    private static func rewriteURIAttribute(
        in line: String,
        baseURL: URL,
        replacement: (URL) -> String
    ) -> String {
        let ns = line as NSString
        let full = NSRange(location: 0, length: ns.length)
        guard let match = uriAttrRegex.firstMatch(in: line, range: full),
              match.numberOfRanges >= 2 else { return line }
        let rawURI = ns.substring(with: match.range(at: 1))
        guard let absURL = URL(string: rawURI, relativeTo: baseURL)?.absoluteURL else { return line }
        let replaced = replacement(absURL)
        return ns.replacingCharacters(in: match.range(at: 1), with: replaced)
    }

    private static func extractAttribute(named name: String, from line: String) -> String? {
        let needle = "\(name)=\""
        var searchStart = line.startIndex
        while let range = line.range(of: needle, range: searchStart..<line.endIndex) {
            // 确保属性名位于边界（行首、逗号或冒号后），避免子串误命中。
            let validBoundary: Bool
            if range.lowerBound == line.startIndex {
                validBoundary = true
            } else {
                let prev = line[line.index(before: range.lowerBound)]
                validBoundary = prev == "," || prev == ":" || prev == " "
            }
            if validBoundary {
                let valueStart = range.upperBound
                if let quoteEnd = line[valueStart..<line.endIndex].firstIndex(of: "\""),
                   quoteEnd > valueStart {
                    return String(line[valueStart..<quoteEnd])
                }
                return nil
            }
            searchStart = range.upperBound
        }
        return nil
    }

    private static func stripAttribute(named name: String, from line: String) -> String {
        let needle = "\(name)=\""
        guard line.contains(needle) else { return line }
        var result = String()
        result.reserveCapacity(line.count)
        var cursor = line.startIndex
        while let range = line.range(of: needle, range: cursor..<line.endIndex) {
            let valueStart = range.upperBound
            guard let quoteEnd = line[valueStart..<line.endIndex].firstIndex(of: "\"") else {
                break
            }
            var removeStart = range.lowerBound
            if removeStart > cursor, line[line.index(before: removeStart)] == "," {
                removeStart = line.index(before: removeStart)
            }
            result.append(contentsOf: line[cursor..<removeStart])
            cursor = line.index(after: quoteEnd)
        }
        result.append(contentsOf: line[cursor..<line.endIndex])
        return result.replacingOccurrences(of: ":,", with: ":")
    }
}

// MARK: - HTTP Range 解析（RFC 7233）

enum HTTPRangeParser {
    /// 解析客户端 `Range: bytes=s-e`（返回闭区间 `start...end`，越界返回 nil）。
    static func parse(_ header: String, totalLength: Int) -> ClosedRange<Int>? {
        guard totalLength > 0 else { return nil }
        let trimmed = header.trimmingCharacters(in: .whitespaces)
        guard trimmed.lowercased().hasPrefix("bytes=") else { return nil }
        let spec = String(trimmed.dropFirst("bytes=".count))
            .split(separator: ",", maxSplits: 1).first.map(String.init)?
            .trimmingCharacters(in: .whitespaces) ?? ""
        let parts = spec.split(separator: "-", maxSplits: 1, omittingEmptySubsequences: false)
        guard parts.count == 2 else { return nil }
        let startStr = parts[0].trimmingCharacters(in: .whitespaces)
        let endStr = parts[1].trimmingCharacters(in: .whitespaces)

        if startStr.isEmpty {
            guard let suffix = Int(endStr), suffix > 0 else { return nil }
            let start = max(0, totalLength - suffix)
            return start...(totalLength - 1)
        }
        guard let start = Int(startStr), start >= 0, start < totalLength else { return nil }
        if endStr.isEmpty {
            return start...(totalLength - 1)
        }
        guard let end = Int(endStr), end >= start else { return nil }
        return start...min(end, totalLength - 1)
    }
}

// MARK: - 限流熔断器与全局内存环缓

final class HLSHostCircuitBreaker {
    private let lock = NSLock()
    private var degradedUntil: [String: Date] = [:]
    private let cooldownSeconds: TimeInterval

    init(cooldownSeconds: TimeInterval = 600) {
        self.cooldownSeconds = cooldownSeconds
    }

    func trip(host: String, statusCode: Int, now: Date = Date()) {
        let key = host.lowercased()
        guard !key.isEmpty else { return }
        let newlyTripped: Bool = lock.withLock {
            let prev = degradedUntil[key]
            degradedUntil[key] = now.addingTimeInterval(cooldownSeconds)
            return prev == nil || prev! <= now
        }
        if newlyTripped {
            AppLogger.shared.log(
                "PLAYER",
                "HLS 并发预拉触发限流熔断 host=\(key) HTTP \(statusCode)，自动退回单连接 \(Int(cooldownSeconds / 60))m"
            )
        }
    }

    func isDegraded(host: String, now: Date = Date()) -> Bool {
        let key = host.lowercased()
        guard !key.isEmpty else { return false }
        return lock.withLock {
            guard let until = degradedUntil[key] else { return false }
            if now >= until {
                degradedUntil.removeValue(forKey: key)
                return false
            }
            return true
        }
    }

    func reset() {
        lock.withLock { degradedUntil.removeAll() }
    }
}

final class HLSSegmentCache {
    struct CachedSegment {
        let data: Data
        let contentType: String
    }

    private struct CacheKey: Hashable {
        let sessionId: String
        let segmentIndex: Int
    }

    private final class Node {
        let key: CacheKey
        var segment: CachedSegment
        var playlistId: Int
        weak var prev: Node?
        var next: Node?

        init(key: CacheKey, segment: CachedSegment, playlistId: Int) {
            self.key = key
            self.segment = segment
            self.playlistId = playlistId
        }
    }

    private let lock = NSLock()
    private var entries: [CacheKey: Node] = [:]
    private var head: Node? // 最久未使用（淘汰端）
    private var tail: Node? // 最近使用
    private var totalBytes: Int = 0

    let maxTotalBytes: Int
    let maxEntryBytes: Int

    init(maxTotalBytes: Int = 32 * 1024 * 1024, maxEntryBytes: Int = 12 * 1024 * 1024) {
        self.maxTotalBytes = maxTotalBytes
        self.maxEntryBytes = maxEntryBytes
    }

    deinit {
        unlinkAllLocked()
    }

    var currentBytes: Int { lock.withLock { totalBytes } }
    var count: Int { lock.withLock { entries.count } }

    func count(sessionId: String) -> Int {
        lock.withLock { entries.keys.filter { $0.sessionId == sessionId }.count }
    }

    func get(sessionId: String, index: Int) -> CachedSegment? {
        let key = CacheKey(sessionId: sessionId, segmentIndex: index)
        return lock.withLock {
            guard let node = entries[key] else { return nil }
            moveToTailLocked(node)
            return node.segment
        }
    }

    func put(sessionId: String, index: Int, playlistId: Int = 0, segment: CachedSegment) {
        let size = segment.data.count
        guard size > 0, size <= maxEntryBytes else { return }
        let key = CacheKey(sessionId: sessionId, segmentIndex: index)
        lock.withLock {
            if let existing = entries[key] {
                totalBytes -= existing.segment.data.count
                existing.segment = segment
                existing.playlistId = playlistId
                totalBytes += size
                moveToTailLocked(existing)
            } else {
                let node = Node(key: key, segment: segment, playlistId: playlistId)
                entries[key] = node
                appendToTailLocked(node)
                totalBytes += size
            }
            evictIfNeededLocked(preserving: key)
        }
    }

    /// 淘汰同一会话、同一子播放列表中已经播过的旧分片（`< keepFromIndex`），避免多轨（音/视频）互相误删。
    func evictOldSegments(sessionId: String, playlistId: Int = 0, beforeIndex keepFromIndex: Int) {
        lock.withLock {
            let stale = entries.compactMap { key, node -> CacheKey? in
                guard key.sessionId == sessionId,
                      node.playlistId == playlistId,
                      key.segmentIndex < keepFromIndex else { return nil }
                return key
            }
            for key in stale {
                if let removed = entries.removeValue(forKey: key) {
                    removeNodeLocked(removed)
                    totalBytes -= removed.segment.data.count
                }
            }
        }
    }

    func removeSession(_ sessionId: String) {
        lock.withLock {
            let keys = entries.keys.filter { $0.sessionId == sessionId }
            for key in keys {
                if let removed = entries.removeValue(forKey: key) {
                    removeNodeLocked(removed)
                    totalBytes -= removed.segment.data.count
                }
            }
        }
    }

    func purgeAll() {
        lock.withLock {
            unlinkAllLocked()
            entries.removeAll()
            totalBytes = 0
        }
    }

    private func evictIfNeededLocked(preserving keepKey: CacheKey) {
        while totalBytes > maxTotalBytes {
            var candidate = head
            if candidate?.key == keepKey {
                candidate = candidate?.next
            }
            guard let victim = candidate else { break }
            removeNodeLocked(victim)
            if let removed = entries.removeValue(forKey: victim.key) {
                totalBytes -= removed.segment.data.count
            }
        }
    }

    private func appendToTailLocked(_ node: Node) {
        node.prev = tail
        node.next = nil
        if let tail {
            tail.next = node
        } else {
            head = node
        }
        tail = node
    }

    private func removeNodeLocked(_ node: Node) {
        let prev = node.prev
        let next = node.next
        if let prev {
            prev.next = next
        } else {
            head = next
        }
        if let next {
            next.prev = prev
        } else {
            tail = prev
        }
        node.prev = nil
        node.next = nil
    }

    private func moveToTailLocked(_ node: Node) {
        guard tail !== node else { return }
        removeNodeLocked(node)
        appendToTailLocked(node)
    }

    private func unlinkAllLocked() {
        var cur = head
        while let node = cur {
            let next = node.next
            node.prev = nil
            node.next = nil
            cur = next
        }
        head = nil
        tail = nil
    }
}

// MARK: - 本地 HLS 并发预拉代理主服务

final class HLSPrefetchProxy {
    static let shared = HLSPrefetchProxy()

    /// 验收专用：-MMShortPrefetchBench 时允许回环 mock 上游进
    /// 预拉代理（正常启动无此参数，loopback 仍被 isEligibleHLS
    /// 拒绝，产品行为零变化）。
    static var acceptanceLoopbackEnabled: Bool {
        ProcessInfo.processInfo.arguments.contains("-MMShortPrefetchBench")
    }

    /// 最近一次预拉接管记录（验收/诊断探针，只含 sid 与计数）。
    private(set) var lastAdoption: (sessionId: String, bytes: Int, started: Int)?

    /// 后台预拉超前分片数（1 当前 + 3 后台预拉 = 最多 4 并发连接）。
    static let defaultPrefetchAhead = 3
    private static let maxActiveSessions = 6

    private enum FetchError: Error {
        case httpStatus(Int)
        case cancelled
        case invalidResponse
        case network(Error)
    }

    private final class InFlightFetch {
        let index: Int
        var isUrgent: Bool
        var task: URLSessionDataTask?
        var waiters: [(Result<HLSSegmentCache.CachedSegment, FetchError>) -> Void]

        init(index: Int,
             isUrgent: Bool,
             waiters: [(Result<HLSSegmentCache.CachedSegment, FetchError>) -> Void]) {
            self.index = index
            self.isUrgent = isUrgent
            self.waiters = waiters
        }
    }

    private final class Session {
        let id: String
        let entryURL: URL
        let headers: [String: String]
        let startAt: Double
        var prefetchAhead: Int
        let createdAt = Date()

        let lock = NSLock()
        var cancelled = false
        var isVOD = false
        var cachedEntryPlaylist: String?
        var cachedSubPlaylists: [Int: String] = [:]
        var nextSegIndex = 0
        var nextPlIndex = 0
        var nextResIndex = 0
        var segments: [Int: HLSPlaylistRewriter.SegmentEntry] = [:]
        var playlists: [Int: HLSPlaylistRewriter.PlaylistEntry] = [:]
        var resources: [Int: HLSPlaylistRewriter.ResourceEntry] = [:]
        var cachedResources: [Int: HLSSegmentCache.CachedSegment] = [:]
        var inFlightSegments: [Int: InFlightFetch] = [:]
        var inFlightPlaylistTasks: [URLSessionDataTask] = []
        var cacheHits = 0
        var inFlightJoins = 0
        var cacheMisses = 0
        var prefetchStarted = 0
        /// 短剧分片预拉（2026-12-24）：未被播放接管前的字节上限与已拉字节；
        /// 接管后 cap 清空恢复正常并发预拉。只内存、短 TTL，见 prewarm。
        var prewarmByteCap: Int?
        var prewarmBytes = 0
        var prewarmExpiresAt: Date?

        init(id: String, entryURL: URL, headers: [String: String], startAt: Double, prefetchAhead: Int) {
            self.id = id
            self.entryURL = entryURL
            self.headers = headers
            self.startAt = max(startAt, 0)
            self.prefetchAhead = max(0, prefetchAhead)
        }

        var hasSensitiveHeaders: Bool {
            headers.keys.contains {
                let lower = $0.lowercased()
                return lower == "authorization" || lower == "cookie"
            }
        }
    }

    private let stateLock = NSLock()
    private let queue = DispatchQueue(label: "app.marcomovie.hls-prefetch-proxy", qos: .userInitiated)
    private var listener: NWListener?
    private var boundPort: UInt16 = 0
    private var sessions: [String: Session] = [:]
    /// 短剧预拉会话登记：entryURL 原文（仅内存 key，不落盘不进日志）→ sid。
    /// 播放 prepare 命中即接管同一会话，已拉清单/首段分片直接复用；
    /// 未接管的过期（TTL）或被新预拉挤掉时 teardown 释放。
    private var prewarmByEntryKey: [String: String] = [:]
    private static let maxPrewarmSessions = 2
    static let prewarmTTLSeconds: TimeInterval = 120

    let cache = HLSSegmentCache()
    let circuitBreaker = HLSHostCircuitBreaker()
    private var memoryWarningObserver: NSObjectProtocol?

    private lazy var sessionDelegate = UpstreamDelegate()
    private lazy var upstreamSession: URLSession = {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.httpMaximumConnectionsPerHost = 6
        cfg.timeoutIntervalForRequest = 15
        cfg.timeoutIntervalForResource = 35
        cfg.waitsForConnectivity = false
        cfg.requestCachePolicy = .reloadIgnoringLocalCacheData
        cfg.httpShouldSetCookies = false
        cfg.urlCache = nil
        return URLSession(configuration: cfg, delegate: sessionDelegate, delegateQueue: nil)
    }()

    init() {
        memoryWarningObserver = NotificationCenter.default.addObserver(
            forName: UIApplication.didReceiveMemoryWarningNotification,
            object: nil,
            queue: nil
        ) { [weak self] _ in
            self?.cache.purgeAll()
            AppLogger.shared.log("PLAYER", "收到内存告警，已清空 HLS 预拉分片缓存")
        }
    }

    deinit {
        if let memoryWarningObserver {
            NotificationCenter.default.removeObserver(memoryWarningObserver)
        }
        listener?.cancel()
        upstreamSession.invalidateAndCancel()
    }

    // MARK: - 对外接口（双引擎统一调用）

    /// 判断是否适合接入本地 HLS 并发预拉：仅远端 http(s) 的明确 `.m3u8` / `hls` 流；
    /// 跳过本机 127.0.0.1 / localhost、file:// 本地文件与非 HLS 格式。
    static func isEligibleHLS(result: PlayResult) -> Bool {
        guard let url = URL(string: result.url),
              let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              let host = url.host?.lowercased(), !host.isEmpty else {
            return false
        }
        if host == "127.0.0.1" || host == "localhost" || host == "::1" {
            return false
        }
        let fmt = (result.format ?? "").lowercased()
        let ext = url.pathExtension.lowercased()
        let abs = url.absoluteString.lowercased()
        return fmt.contains("m3u8") || fmt.contains("hls") || fmt.contains("mpegurl")
            || ext == "m3u8" || abs.contains(".m3u8")
    }

    /// 准备播放 URL：开关开启、符合 HLS 条件且本地回环代理就绪时返回本机代理地址与 sessionId；
    /// 任意异常/关闭开关/非 HLS 均无损回退返回原始 `result.url`（`sessionId = nil`）。
    func preparePlaybackURL(
        for result: PlayResult,
        startAt: Double = 0,
        enabled: Bool = AppStore.shared.settings.hlsPrefetchEnabled,
        prefetchAhead: Int = HLSPrefetchProxy.defaultPrefetchAhead,
        allowLoopbackUpstreamForTests: Bool = false
    ) -> (urlString: String, sessionId: String?) {
        guard enabled,
              (allowLoopbackUpstreamForTests || Self.acceptanceLoopbackEnabled
               || Self.isEligibleHLS(result: result)),
              let entryURL = URL(string: result.url),
              let port = ensureStarted() else {
            return (result.url, nil)
        }

        if let adopted = adoptPrewarmSession(for: result, entryURL: entryURL, port: port) {
            return adopted
        }
        let sid = UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(16).lowercased()
        let session = Session(
            id: sid,
            entryURL: entryURL,
            headers: result.headers,
            startAt: startAt,
            prefetchAhead: prefetchAhead
        )
        let evicted: [Session] = stateLock.withLock {
            var dropped: [Session] = []
            while sessions.count >= Self.maxActiveSessions {
                if let oldestKey = sessions.min(by: { $0.value.createdAt < $1.value.createdAt })?.key,
                   let old = sessions.removeValue(forKey: oldestKey) {
                    dropped.append(old)
                } else {
                    break
                }
            }
            sessions[sid] = session
            return dropped
        }
        for old in evicted {
            teardownSession(old)
        }
        let localURL = "http://127.0.0.1:\(port)/hls/\(sid)/index.m3u8"
        AppLogger.shared.log(
            "PLAYER",
            "HLS 本地预拉就绪 sid=\(sid) host=\(entryURL.host ?? "-") ahead=\(prefetchAhead) startAt=\(Int(max(startAt, 0)))s"
        )
        return (localURL, sid)
    }

    /// 取消并释放指定会话的全部在途并发拉取与缓存分片（切集/切引擎/stop/deinit 调用）。
    func cancelSession(_ sessionId: String?) {
        guard let sessionId, !sessionId.isEmpty else { return }
        let removed: Session? = stateLock.withLock {
            prewarmByEntryKey = prewarmByEntryKey.filter { $0.value != sessionId }
            return sessions.removeValue(forKey: sessionId)
        }
        if let removed {
            teardownSession(removed)
        }
    }

    // MARK: - 短剧首段分片预拉（2026-12-24）

    /// 预建会话并拉清单+首段分片进内存缓存，等播放时 prepare 接管复用。
    /// 双引擎播放都经 PlaybackProxy.prepare 走本代理，故接管后 AV/mpv
    /// 都能吃到预拉缓存。maxSegments 含首片；byteCap 为软上限（单片大小
    /// 拉完才知，超限后取消其余在途预拉）。返回是否已启动预拉。
    @discardableResult
    func prewarm(result: PlayResult, maxSegments: Int, byteCap: Int,
                 enabled: Bool = AppStore.shared.settings.hlsPrefetchEnabled,
                 allowLoopbackUpstreamForTests: Bool = false) -> Bool {
        guard enabled, maxSegments > 0, byteCap > 0,
              (allowLoopbackUpstreamForTests || Self.acceptanceLoopbackEnabled
               || Self.isEligibleHLS(result: result)),
              let entryURL = URL(string: result.url),
              let port = ensureStarted() else { return false }
        let key = result.url
        if let sid = stateLock.withLock({ prewarmByEntryKey[key] }),
           lookupSession(sid) != nil {
            return true
        }
        let prepared = preparePlaybackURL(
            for: result, startAt: 0, enabled: enabled,
            prefetchAhead: maxSegments - 1,
            allowLoopbackUpstreamForTests: allowLoopbackUpstreamForTests)
        guard let sid = prepared.sessionId, let session = lookupSession(sid) else {
            return false
        }
        let evicted: [Session] = stateLock.withLock {
            var dropped: [Session] = []
            while prewarmByEntryKey.count >= Self.maxPrewarmSessions,
                  let oldest = prewarmByEntryKey
                    .compactMap({ k, v in sessions[v].map { (k, $0) } })
                    .min(by: { $0.1.createdAt < $1.1.createdAt }) {
                prewarmByEntryKey.removeValue(forKey: oldest.0)
                if let old = sessions.removeValue(forKey: oldest.1.id) {
                    dropped.append(old)
                }
            }
            prewarmByEntryKey[key] = sid
            return dropped
        }
        for old in evicted { teardownSession(old) }
        session.lock.withLock {
            session.prewarmByteCap = byteCap
            session.prewarmExpiresAt = Date().addingTimeInterval(Self.prewarmTTLSeconds)
        }
        AppLogger.shared.log(
            "PLAYER",
            "短剧分片预拉启动 sid=\(sid) host=\(entryURL.host ?? "-") maxSeg=\(maxSegments) capKB=\(byteCap / 1024)")
        // 回环请求入口清单触发解析+首窗预拉；主清单再请求首个子清单。
        let indexURL = "http://127.0.0.1:\(port)/hls/\(sid)/index.m3u8"
        Task.detached(priority: .utility) { [weak self] in
            guard let self, let url = URL(string: indexURL) else { return }
            var req = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData,
                                 timeoutInterval: 15)
            if let (data, _) = try? await URLSession.shared.data(for: req),
               let text = String(data: data, encoding: .utf8),
               let range = text.range(of: "/hls/\(sid)/pl/") {
                let tail = text[range.lowerBound...]
                if let end = tail.firstIndex(where: { $0 == "\n" || $0 == "\"" }),
                   let subURL = URL(string: "http://127.0.0.1:\(port)" + String(tail[..<end])) {
                    req.url = subURL
                    _ = try? await URLSession.shared.data(for: req)
                }
            }
            try? await Task.sleep(nanoseconds: UInt64(Self.prewarmTTLSeconds * 1_000_000_000))
            self.expirePrewarm(key: key, sid: sid)
        }
        return true
    }

    /// 播放接管预拉会话：同入口 URL+同请求头+未过期才复用，
    /// 否则旧会话作废走新建。日志只记 host/字节/片数，不记直链。
    private func adoptPrewarmSession(for result: PlayResult, entryURL: URL,
                                     port: Int) -> (urlString: String, sessionId: String?)? {
        let key = result.url
        guard let sid = stateLock.withLock({ prewarmByEntryKey[key] }),
              let session = lookupSession(sid) else { return nil }
        let reusable: Bool = session.lock.withLock {
            !session.cancelled && session.headers == result.headers
                && (session.prewarmExpiresAt.map { $0 > Date() } ?? false)
        }
        stateLock.withLock { _ = prewarmByEntryKey.removeValue(forKey: key) }
        guard reusable else {
            cancelSession(sid)
            return nil
        }
        let (bytes, started): (Int, Int) = session.lock.withLock {
            let snapshot = (session.prewarmBytes, session.prefetchStarted)
            session.prewarmByteCap = nil
            session.prewarmExpiresAt = nil
            session.prefetchAhead = Self.defaultPrefetchAhead
            return snapshot
        }
        lastAdoption = (sessionId: sid, bytes: bytes, started: started)
        AppLogger.shared.log(
            "PLAYER",
            "短剧分片预拉接管 sid=\(sid) host=\(entryURL.host ?? "-") prewarmBytes=\(bytes) prewarmSegs=\(started)")
        return ("http://127.0.0.1:\(port)/hls/\(sid)/index.m3u8", sid)
    }

    private func expirePrewarm(key: String, sid: String) {
        let stillRegistered: Bool = stateLock.withLock {
            guard prewarmByEntryKey[key] == sid else { return false }
            prewarmByEntryKey.removeValue(forKey: key)
            return true
        }
        if stillRegistered {
            AppLogger.shared.log("PLAYER", "短剧分片预拉过期释放 sid=\(sid)")
            cancelSession(sid)
        }
    }

    /// 取消全部预拉会话的在途分片拉取（当前集卡顿/切条/hide）；
    /// 已拉进缓存的保留等接管或 TTL 过期，不抢当前集带宽。
    func cancelPrewarmInFlight() {
        let sids = stateLock.withLock { Array(prewarmByEntryKey.values) }
        for sid in sids {
            if let session = lookupSession(sid) {
                cancelBackgroundPrefetches(session: session)
            }
        }
    }

    /// 预拉统计（单测/探针）：登记中的预拉会话数与已拉字节合计。
    func prewarmStats() -> (sessions: Int, bytes: Int) {
        let sids = stateLock.withLock { Array(prewarmByEntryKey.values) }
        var bytes = 0
        for sid in sids {
            if let session = lookupSession(sid) {
                bytes += session.lock.withLock { session.prewarmBytes }
            }
        }
        return (sids.count, bytes)
    }

    /// 指定入口的预拉快照（验收等完成信号用）：已拉字节、
    /// 已启动片数、已入缓存片数；无登记返回 nil。
    func prewarmSnapshot(for result: PlayResult)
        -> (bytes: Int, started: Int, cachedSegments: Int)? {
        guard let sid = stateLock.withLock({ prewarmByEntryKey[result.url] }),
              let session = lookupSession(sid) else { return nil }
        let (bytes, started) = session.lock.withLock {
            (session.prewarmBytes, session.prefetchStarted)
        }
        return (bytes, started, cache.count(sessionId: sid))
    }

    /// 丢弃指定入口的预拉会话（验收对照组清场；正常路径不用）。
    func discardPrewarm(for result: PlayResult) {
        if let sid = stateLock.withLock({ prewarmByEntryKey.removeValue(forKey: result.url) }) {
            cancelSession(sid)
        }
        lastAdoption = nil
    }

    /// 读取会话统计（供单测与诊断使用）。
    func stats(for sessionId: String) -> (hits: Int, joins: Int, misses: Int, prefetched: Int)? {
        guard let session = lookupSession(sessionId) else { return nil }
        return session.lock.withLock {
            (session.cacheHits, session.inFlightJoins, session.cacheMisses, session.prefetchStarted)
        }
    }

    // MARK: - 回环监听管理（后台挂起断开后自动自愈重建）

    @discardableResult
    func ensureStarted() -> Int? {
        stateLock.lock()
        if boundPort > 0, listener != nil {
            let p = Int(boundPort)
            stateLock.unlock()
            return p
        }
        stateLock.unlock()

        let params = NWParameters.tcp
        params.allowLocalEndpointReuse = true
        params.requiredLocalEndpoint = NWEndpoint.hostPort(host: .ipv4(.loopback), port: .any)

        guard let newListener = try? NWListener(using: params) else { return nil }
        let ready = DispatchSemaphore(value: 0)
        var resolvedPort: UInt16 = 0
        var signaled = false
        let signalOnce = {
            if !signaled {
                signaled = true
                ready.signal()
            }
        }

        newListener.stateUpdateHandler = { [weak self] state in
            switch state {
            case .ready:
                if let port = newListener.port?.rawValue, port > 0 {
                    resolvedPort = port
                    self?.stateLock.withLock {
                        if self?.listener === newListener {
                            self?.boundPort = port
                        }
                    }
                }
                signalOnce()
            case .failed, .cancelled:
                // 后台挂起或系统回收端口后清零，下次播放自动重新绑定而不卡死在失效端口。
                self?.stateLock.withLock {
                    if self?.listener === newListener {
                        self?.listener = nil
                        self?.boundPort = 0
                    }
                }
                signalOnce()
            default:
                break
            }
        }
        newListener.newConnectionHandler = { [weak self] connection in
            self?.handleConnection(connection)
        }

        let alreadyRunningPort: Int? = stateLock.withLock {
            if boundPort > 0, listener != nil {
                return Int(boundPort)
            }
            listener = newListener
            return nil
        }
        if let alreadyRunningPort {
            newListener.cancel()
            return alreadyRunningPort
        }

        newListener.start(queue: queue)
        _ = ready.wait(timeout: .now() + 2.0)

        return stateLock.withLock {
            let p = boundPort > 0 ? Int(boundPort) : (resolvedPort > 0 ? Int(resolvedPort) : nil)
            if p == nil, listener === newListener {
                listener?.cancel()
                listener = nil
                boundPort = 0
            }
            return p
        }
    }

    private func lookupSession(_ sid: String) -> Session? {
        stateLock.withLock { sessions[sid] }
    }

    private func teardownSession(_ session: Session) {
        let (tasks, waitersList, statsSnapshot): ([URLSessionDataTask], [[(Result<HLSSegmentCache.CachedSegment, FetchError>) -> Void]], (Int, Int, Int, Int)) =
            session.lock.withLock {
                session.cancelled = true
                var allTasks = session.inFlightPlaylistTasks
                session.inFlightPlaylistTasks.removeAll()
                var allWaiters: [[(Result<HLSSegmentCache.CachedSegment, FetchError>) -> Void]] = []
                for (_, inflight) in session.inFlightSegments {
                    if let t = inflight.task { allTasks.append(t) }
                    allWaiters.append(inflight.waiters)
                }
                session.inFlightSegments.removeAll()
                session.cachedResources.removeAll()
                return (allTasks, allWaiters, (session.cacheHits, session.inFlightJoins, session.cacheMisses, session.prefetchStarted))
            }
        for t in tasks { t.cancel() }
        for waiters in waitersList {
            for w in waiters { w(.failure(.cancelled)) }
        }
        cache.removeSession(session.id)
        if statsSnapshot.0 + statsSnapshot.1 + statsSnapshot.2 > 0 {
            AppLogger.shared.log(
                "PLAYER",
                "HLS 预拉结束 sid=\(session.id) 命中=\(statsSnapshot.0) 复用在途=\(statsSnapshot.1) 冷拉=\(statsSnapshot.2) 预拉=\(statsSnapshot.3)"
            )
        }
    }

    // MARK: - HTTP 连接与路由分发

    private func handleConnection(_ connection: NWConnection) {
        connection.start(queue: queue)
        receiveRequest(on: connection, buffer: Data())
    }

    private func receiveRequest(on connection: NWConnection, buffer: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 32_768) { [weak self] data, _, isComplete, error in
            guard let self else { connection.cancel(); return }
            if error != nil {
                connection.cancel()
                return
            }
            var acc = buffer
            if let data { acc.append(data) }
            if acc.count > 64 * 1024 {
                self.sendResponse(on: connection, status: 431, contentType: "text/plain", body: Data())
                return
            }
            if let sep = acc.range(of: Data("\r\n\r\n".utf8)) {
                self.dispatchRequest(headData: Data(acc[..<sep.lowerBound]), on: connection)
                return
            }
            if isComplete {
                connection.cancel()
                return
            }
            self.receiveRequest(on: connection, buffer: acc)
        }
    }

    private func dispatchRequest(headData: Data, on connection: NWConnection) {
        guard let headText = String(data: headData, encoding: .isoLatin1) else {
            sendResponse(on: connection, status: 400, contentType: "text/plain", body: Data())
            return
        }
        let lines = headText.components(separatedBy: "\r\n")
        guard let reqLine = lines.first else {
            sendResponse(on: connection, status: 400, contentType: "text/plain", body: Data())
            return
        }
        let parts = reqLine.split(separator: " ")
        guard parts.count >= 2 else {
            sendResponse(on: connection, status: 400, contentType: "text/plain", body: Data())
            return
        }
        let method = String(parts[0]).uppercased()
        guard method == "GET" || method == "HEAD" else {
            sendResponse(on: connection, status: 405, contentType: "text/plain", body: Data())
            return
        }
        let headOnly = (method == "HEAD")
        let rawPath = String(parts[1])
        let pathOnly = rawPath.split(separator: "?", maxSplits: 1).first.map(String.init) ?? rawPath

        var reqHeaders: [String: String] = [:]
        for line in lines.dropFirst() {
            guard let colon = line.firstIndex(of: ":") else { continue }
            let k = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
            let v = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            reqHeaders[k] = v
        }

        // 路由：/hls/<sid>/index.m3u8 | /hls/<sid>/pl/<idx>.m3u8 | /hls/<sid>/seg/<idx>.<ext> | /hls/<sid>/res/<idx>
        let comps = pathOnly.split(separator: "/").map(String.init)
        guard comps.count >= 3, comps[0] == "hls", let session = lookupSession(comps[1]) else {
            sendResponse(on: connection, status: 404, contentType: "text/plain", body: Data())
            return
        }

        let isCancelled = session.lock.withLock { session.cancelled }
        guard !isCancelled else {
            sendResponse(on: connection, status: 410, contentType: "text/plain", body: Data())
            return
        }

        if comps.count == 3, comps[2] == "index.m3u8" {
            servePlaylist(session: session, subPlaylistIndex: nil, headOnly: headOnly, on: connection)
            return
        }
        if comps.count == 4, comps[2] == "pl",
           let idx = Int(comps[3].split(separator: ".").first.map(String.init) ?? "") {
            servePlaylist(session: session, subPlaylistIndex: idx, headOnly: headOnly, on: connection)
            return
        }
        if comps.count == 4, comps[2] == "seg",
           let idx = Int(comps[3].split(separator: ".").first.map(String.init) ?? "") {
            serveSegment(session: session, index: idx, rangeHeader: reqHeaders["range"], headOnly: headOnly, on: connection)
            return
        }
        if comps.count == 4, comps[2] == "res",
           let idx = Int(comps[3]) {
            serveResource(session: session, index: idx, rangeHeader: reqHeaders["range"], headOnly: headOnly, on: connection)
            return
        }
        sendResponse(on: connection, status: 404, contentType: "text/plain", body: Data())
    }

    // MARK: - Playlist 处理

    private func servePlaylist(
        session: Session,
        subPlaylistIndex: Int?,
        headOnly: Bool,
        on connection: NWConnection
    ) {
        let cachedAndTarget: (cached: String?, targetURL: URL?) = session.lock.withLock {
            if let subIdx = subPlaylistIndex {
                return (session.cachedSubPlaylists[subIdx], session.playlists[subIdx]?.url)
            } else {
                return (session.cachedEntryPlaylist, session.entryURL)
            }
        }
        if let cached = cachedAndTarget.cached {
            let body = Data(cached.utf8)
            sendResponse(
                on: connection,
                status: 200,
                contentType: "application/vnd.apple.mpegurl",
                body: headOnly ? Data() : body,
                explicitContentLength: body.count
            )
            return
        }
        guard let targetURL = cachedAndTarget.targetURL else {
            sendResponse(on: connection, status: 404, contentType: "text/plain", body: Data())
            return
        }

        let req = buildUpstreamRequest(url: targetURL, headers: session.headers, byteRange: nil)
        let allowInsecureTLS = !session.hasSensitiveHeaders
        let task = upstreamSession.dataTask(with: req) { [weak self] data, response, error in
            guard let self else { connection.cancel(); return }
            if let error {
                let ns = error as NSError
                if ns.code == NSURLErrorCancelled {
                    connection.cancel()
                    return
                }
                self.sendResponse(on: connection, status: 502, contentType: "text/plain", body: Data())
                return
            }
            guard let http = response as? HTTPURLResponse else {
                self.sendResponse(on: connection, status: 502, contentType: "text/plain", body: Data())
                return
            }
            guard (200...299).contains(http.statusCode), let data else {
                self.sendResponse(on: connection, status: http.statusCode, contentType: "text/plain", body: Data())
                return
            }

            let finalURL = http.url ?? targetURL
            let text = String(data: data, encoding: .utf8) ?? String(data: data, encoding: .isoLatin1) ?? ""
            guard HLSPlaylistRewriter.isValidM3U8(text) else {
                // 非 M3U8 响应（例如入口写着 .m3u8 实为 MP4 直链）：302 透明回退交还播放器直连。
                AppLogger.shared.log("PLAYER", "HLS 代理检测到非 M3U8 响应，302 回退直连 host=\(finalURL.host ?? "-")")
                self.sendRedirect(on: connection, location: finalURL.absoluteString)
                return
            }

            let port = self.stateLock.withLock { self.boundPort }
            let prefix = "http://127.0.0.1:\(port)/hls/\(session.id)"

            let currentPlaylistId = (subPlaylistIndex ?? -1) + 1
            let (rewrite, warmStartIndex, shouldWarm): (HLSPlaylistRewriter.RewriteResult, Int, Bool) =
                session.lock.withLock {
                    let result = HLSPlaylistRewriter.parseAndRewrite(
                        content: text,
                        baseURL: finalURL,
                        sessionPrefix: prefix,
                        playlistId: currentPlaylistId,
                        segmentStartIndex: session.nextSegIndex,
                        playlistStartIndex: session.nextPlIndex,
                        resourceStartIndex: session.nextResIndex
                    )
                    session.nextSegIndex += result.segments.count
                    session.nextPlIndex += result.subPlaylists.count
                    session.nextResIndex += result.resources.count
                    for s in result.segments { session.segments[s.index] = s }
                    for p in result.subPlaylists { session.playlists[p.index] = p }
                    for r in result.resources { session.resources[r.index] = r }
                    if result.isVOD || result.isMaster {
                        if result.isVOD { session.isVOD = true }
                        if let subIdx = subPlaylistIndex {
                            session.cachedSubPlaylists[subIdx] = result.rewrittenContent
                        } else {
                            session.cachedEntryPlaylist = result.rewrittenContent
                        }
                    } else if session.segments.count > 64 {
                        // 直播流长时间滚动刷新时淘汰旧分片索引，保证内存 O(1) 有界。
                        let keepThreshold = session.nextSegIndex - 64
                        session.segments = session.segments.filter { $0.key >= keepThreshold }
                    }
                    let startIdx = result.segmentIndex(forStartAt: session.startAt)
                    return (result, startIdx, result.isVOD && !result.segments.isEmpty && !session.cancelled)
                }

            let body = Data(rewrite.rewrittenContent.utf8)
            self.sendResponse(
                on: connection,
                status: 200,
                contentType: "application/vnd.apple.mpegurl",
                body: headOnly ? Data() : body,
                explicitContentLength: body.count
            )

            // VOD 播放列表就绪后立即按 startAt 位置启动首窗口并行预拉（含起播片及其后 3 片）。
            if shouldWarm {
                self.schedulePrefetchWindow(session: session, from: warmStartIndex, includeCurrent: true)
            }
        }
        sessionDelegate.configure(taskId: task.taskIdentifier, headers: session.headers, allowInsecureTLS: allowInsecureTLS)
        session.lock.withLock {
            if !session.cancelled {
                session.inFlightPlaylistTasks.append(task)
            }
        }
        task.resume()
    }

    // MARK: - 分片与资源处理（含并发预拉调度）

    private func serveSegment(
        session: Session,
        index: Int,
        rangeHeader: String?,
        headOnly: Bool,
        on connection: NWConnection
    ) {
        let entry: HLSPlaylistRewriter.SegmentEntry? = session.lock.withLock {
            session.segments[index]
        }
        guard let entry else {
            sendResponse(on: connection, status: 404, contentType: "text/plain", body: Data())
            return
        }

        // 先触发同子列表当前窗口并发预拉（N+1..N+3）并淘汰该子列表已播旧分片，再立刻响应播放器当前分片。
        cache.evictOldSegments(sessionId: session.id, playlistId: entry.playlistId, beforeIndex: index - 1)
        schedulePrefetchWindow(session: session, from: index, includeCurrent: false)

        if let cached = cache.get(sessionId: session.id, index: index) {
            session.lock.withLock { session.cacheHits += 1 }
            sendSegmentData(cached, rangeHeader: rangeHeader, headOnly: headOnly, on: connection)
            return
        }

        fetchSegment(session: session, index: index, isUrgent: true) { [weak self] result in
            guard let self else { connection.cancel(); return }
            switch result {
            case .success(let seg):
                self.sendSegmentData(seg, rangeHeader: rangeHeader, headOnly: headOnly, on: connection)
            case .failure(.httpStatus(let code)):
                self.sendResponse(on: connection, status: code, contentType: "text/plain", body: Data())
            case .failure(.cancelled):
                connection.cancel()
            case .failure:
                self.sendResponse(on: connection, status: 502, contentType: "text/plain", body: Data())
            }
        }
    }

    private func serveResource(
        session: Session,
        index: Int,
        rangeHeader: String?,
        headOnly: Bool,
        on connection: NWConnection
    ) {
        let (cached, entry): (HLSSegmentCache.CachedSegment?, HLSPlaylistRewriter.ResourceEntry?) =
            session.lock.withLock {
                (session.cachedResources[index], session.resources[index])
            }
        if let cached {
            sendSegmentData(cached, rangeHeader: rangeHeader, headOnly: headOnly, on: connection)
            return
        }
        guard let entry else {
            sendResponse(on: connection, status: 404, contentType: "text/plain", body: Data())
            return
        }
        let req = buildUpstreamRequest(url: entry.url, headers: session.headers, byteRange: entry.byteRange)
        let allowInsecureTLS = !session.hasSensitiveHeaders
        let task = upstreamSession.dataTask(with: req) { [weak self] data, response, error in
            guard let self else { connection.cancel(); return }
            if error != nil {
                self.sendResponse(on: connection, status: 502, contentType: "text/plain", body: Data())
                return
            }
            guard let http = response as? HTTPURLResponse else {
                self.sendResponse(on: connection, status: 502, contentType: "text/plain", body: Data())
                return
            }
            guard (200...299).contains(http.statusCode), let rawData = data else {
                self.sendResponse(on: connection, status: http.statusCode, contentType: "text/plain", body: Data())
                return
            }
            let finalData = Self.applyByteRangeFallback(
                rawData: rawData,
                statusCode: http.statusCode,
                expectedRange: entry.byteRange
            )
            let ct = http.value(forHTTPHeaderField: "Content-Type") ?? "application/octet-stream"
            let seg = HLSSegmentCache.CachedSegment(data: finalData, contentType: ct)
            if finalData.count <= 2 * 1024 * 1024 {
                session.lock.withLock {
                    if !session.cancelled { session.cachedResources[index] = seg }
                }
            }
            self.sendSegmentData(seg, rangeHeader: rangeHeader, headOnly: headOnly, on: connection)
        }
        sessionDelegate.configure(taskId: task.taskIdentifier, headers: session.headers, allowInsecureTLS: allowInsecureTLS)
        session.lock.withLock {
            if !session.cancelled { session.inFlightPlaylistTasks.append(task) }
        }
        task.resume()
    }

    private func schedulePrefetchWindow(session: Session, from currentIndex: Int, includeCurrent: Bool) {
        let (isVOD, ahead, firstHost, staleTasks, targets): (Bool, Int, String, [URLSessionDataTask], [Int]) =
            session.lock.withLock {
                guard !session.cancelled, session.isVOD, session.prefetchAhead > 0 || includeCurrent,
                      let anchor = session.segments[currentIndex] else {
                    return (false, 0, "", [], [])
                }
                let pid = anchor.playlistId
                let host = anchor.url.host
                    ?? session.segments[currentIndex + 1]?.url.host
                    ?? session.entryURL.host ?? ""
                let minIdx = currentIndex
                let maxIdx = currentIndex + session.prefetchAhead

                // Seek 跳转到新位置时，仅取消同一子列表窗口外仍在跑的旧后台预拉任务，避免多轨（音/视频）互相取消。
                var toCancel: [URLSessionDataTask] = []
                for (idx, inflight) in session.inFlightSegments
                where !inflight.isUrgent
                    && session.segments[idx]?.playlistId == pid
                    && (idx < minIdx || idx > maxIdx) {
                    if let t = inflight.task { toCancel.append(t) }
                    session.inFlightSegments.removeValue(forKey: idx)
                }

                let start = includeCurrent ? currentIndex : (currentIndex + 1)
                var idxs: [Int] = []
                if start <= maxIdx {
                    for idx in start...maxIdx where session.segments[idx]?.playlistId == pid {
                        idxs.append(idx)
                    }
                }
                return (true, session.prefetchAhead, host, toCancel, idxs)
            }

        for t in staleTasks { t.cancel() }
        guard isVOD, !targets.isEmpty else { return }
        if circuitBreaker.isDegraded(host: firstHost) {
            return
        }
        for idx in targets {
            if cache.get(sessionId: session.id, index: idx) != nil { continue }
            fetchSegment(session: session, index: idx, isUrgent: false, completion: nil)
        }
    }

    private func fetchSegment(
        session: Session,
        index: Int,
        isUrgent: Bool,
        completion: ((Result<HLSSegmentCache.CachedSegment, FetchError>) -> Void)?
    ) {
        if let cached = cache.get(sessionId: session.id, index: index) {
            completion?(.success(cached))
            return
        }

        let action: (entry: HLSPlaylistRewriter.SegmentEntry?, inflight: InFlightFetch?, shouldStart: Bool) =
            session.lock.withLock {
                guard !session.cancelled else { return (nil, nil, false) }
                // 预拉字节软上限：已超限不再启动新的后台预拉（urgent 播放请求不受限）。
                if !isUrgent, let cap = session.prewarmByteCap,
                   session.prewarmBytes >= cap {
                    return (nil, nil, false)
                }
                guard let entry = session.segments[index] else { return (nil, nil, false) }
                if let existing = session.inFlightSegments[index] {
                    if let completion { existing.waiters.append(completion) }
                    if isUrgent {
                        session.inFlightJoins += 1
                        if !existing.isUrgent {
                            existing.isUrgent = true
                            existing.task?.priority = URLSessionTask.highPriority
                        }
                    }
                    return (entry, existing, false)
                }
                let created = InFlightFetch(
                    index: index,
                    isUrgent: isUrgent,
                    waiters: completion.map { [$0] } ?? []
                )
                session.inFlightSegments[index] = created
                if isUrgent {
                    session.cacheMisses += 1
                } else {
                    session.prefetchStarted += 1
                }
                return (entry, created, true)
            }

        guard let entry = action.entry else {
            completion?(.failure(.cancelled))
            return
        }
        guard action.shouldStart, let inflight = action.inflight else {
            return
        }

        let req = buildUpstreamRequest(url: entry.url, headers: session.headers, byteRange: entry.byteRange)
        let allowInsecureTLS = !session.hasSensitiveHeaders
        let task = upstreamSession.dataTask(with: req) { [weak self] data, response, error in
            guard let self else { return }
            let waiters = self.finishInFlight(session: session, index: index, inflight: inflight)

            if let error {
                let ns = error as NSError
                let err: FetchError = (ns.code == NSURLErrorCancelled) ? .cancelled : .network(error)
                for w in waiters { w(.failure(err)) }
                return
            }
            guard let http = response as? HTTPURLResponse else {
                for w in waiters { w(.failure(.invalidResponse)) }
                return
            }
            guard (200...299).contains(http.statusCode), let rawData = data else {
                let status = http.statusCode
                if status == 403 || status == 429 || status == 503,
                   let host = (http.url ?? entry.url).host {
                    self.circuitBreaker.trip(host: host, statusCode: status)
                    self.cancelBackgroundPrefetches(session: session)
                }
                for w in waiters { w(.failure(.httpStatus(status))) }
                return
            }

            let finalData = Self.applyByteRangeFallback(
                rawData: rawData,
                statusCode: http.statusCode,
                expectedRange: entry.byteRange
            )
            let ct = Self.normalizedSegmentContentType(
                upstreamContentType: http.value(forHTTPHeaderField: "Content-Type"),
                url: entry.url,
                slicedFromByteRange: entry.byteRange != nil
            )
            let seg = HLSSegmentCache.CachedSegment(data: finalData, contentType: ct)
            let stillActive = session.lock.withLock { !session.cancelled }
            if stillActive {
                self.cache.put(sessionId: session.id, index: index, playlistId: entry.playlistId, segment: seg)
            }
            let overCap: Bool = session.lock.withLock {
                guard session.prewarmByteCap != nil else { return false }
                session.prewarmBytes += finalData.count
                return session.prewarmBytes >= (session.prewarmByteCap ?? Int.max)
            }
            if overCap {
                AppLogger.shared.log(
                    "PLAYER",
                    "短剧分片预拉达字节上限 sid=\(session.id) bytes=\(session.lock.withLock { session.prewarmBytes })")
                self.cancelBackgroundPrefetches(session: session)
            }
            for w in waiters { w(.success(seg)) }
        }
        task.priority = isUrgent ? URLSessionTask.highPriority : URLSessionTask.defaultPriority
        sessionDelegate.configure(taskId: task.taskIdentifier, headers: session.headers, allowInsecureTLS: allowInsecureTLS)
        let shouldResume: Bool = session.lock.withLock {
            guard !session.cancelled, session.inFlightSegments[index] === inflight else { return false }
            inflight.task = task
            return true
        }
        if shouldResume {
            task.resume()
        } else {
            task.cancel()
        }
    }

    private func finishInFlight(
        session: Session,
        index: Int,
        inflight: InFlightFetch
    ) -> [(Result<HLSSegmentCache.CachedSegment, FetchError>) -> Void] {
        session.lock.withLock {
            if session.inFlightSegments[index] === inflight {
                session.inFlightSegments.removeValue(forKey: index)
            }
            let w = inflight.waiters
            inflight.waiters.removeAll()
            return w
        }
    }

    private func cancelBackgroundPrefetches(session: Session) {
        let tasks: [URLSessionDataTask] = session.lock.withLock {
            var toCancel: [URLSessionDataTask] = []
            for (idx, inflight) in session.inFlightSegments where !inflight.isUrgent {
                if let t = inflight.task { toCancel.append(t) }
                session.inFlightSegments.removeValue(forKey: idx)
            }
            return toCancel
        }
        for t in tasks { t.cancel() }
    }

    // MARK: - 上游请求与本地 HTTP 响应构造

    private func buildUpstreamRequest(
        url: URL,
        headers: [String: String],
        byteRange: HLSPlaylistRewriter.ByteRange?
    ) -> URLRequest {
        var req = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 15)
        req.httpMethod = "GET"
        var hasUA = false
        for (k, v) in headers {
            req.setValue(v, forHTTPHeaderField: k)
            if k.caseInsensitiveCompare("User-Agent") == .orderedSame { hasUA = true }
        }
        if !hasUA {
            req.setValue(HTTPClient.browserUserAgent, forHTTPHeaderField: "User-Agent")
        }
        if let byteRange {
            let end = byteRange.offset + byteRange.length - 1
            req.setValue("bytes=\(byteRange.offset)-\(end)", forHTTPHeaderField: "Range")
        }
        return req
    }

    static func applyByteRangeFallback(
        rawData: Data,
        statusCode: Int,
        expectedRange: HLSPlaylistRewriter.ByteRange?
    ) -> Data {
        guard let expectedRange, statusCode == 200 else { return rawData }
        let start = Int(expectedRange.offset)
        let length = Int(expectedRange.length)
        guard start >= 0, length > 0, start < rawData.count else { return rawData }
        let end = min(start + length, rawData.count)
        return Data(rawData[start..<end])
    }

    private static func normalizedSegmentContentType(
        upstreamContentType: String?,
        url: URL,
        slicedFromByteRange: Bool
    ) -> String {
        let lower = (upstreamContentType ?? "").lowercased()
        // PNG/JPEG 伪装分片切片后上报标准 video/mp2t，避免 AVPlayer/FFmpeg 按图片 MIME 拒绝。
        if slicedFromByteRange || lower.hasPrefix("image/") || lower.isEmpty {
            switch url.pathExtension.lowercased() {
            case "m4s", "mp4", "m4v": return "video/mp4"
            case "aac": return "audio/aac"
            default: return "video/mp2t"
            }
        }
        return upstreamContentType ?? "video/mp2t"
    }

    private func sendSegmentData(
        _ seg: HLSSegmentCache.CachedSegment,
        rangeHeader: String?,
        headOnly: Bool,
        on connection: NWConnection
    ) {
        let total = seg.data.count
        if let rangeHeader, let range = HTTPRangeParser.parse(rangeHeader, totalLength: total) {
            let slice = headOnly ? Data() : Data(seg.data[range])
            let len = range.upperBound - range.lowerBound + 1
            let header = "HTTP/1.1 206 Partial Content\r\n"
                + "Content-Type: \(seg.contentType)\r\n"
                + "Accept-Ranges: bytes\r\n"
                + "Content-Range: bytes \(range.lowerBound)-\(range.upperBound)/\(total)\r\n"
                + "Content-Length: \(len)\r\n"
                + "Connection: close\r\n\r\n"
            sendRaw(header: header, body: slice, on: connection)
            return
        }
        let header = "HTTP/1.1 200 OK\r\n"
            + "Content-Type: \(seg.contentType)\r\n"
            + "Accept-Ranges: bytes\r\n"
            + "Content-Length: \(total)\r\n"
            + "Connection: close\r\n\r\n"
        sendRaw(header: header, body: headOnly ? Data() : seg.data, on: connection)
    }

    private func sendResponse(
        on connection: NWConnection,
        status: Int,
        contentType: String,
        body: Data,
        explicitContentLength: Int? = nil
    ) {
        let reason = HTTPURLResponse.localizedString(forStatusCode: status)
        let len = explicitContentLength ?? body.count
        let header = "HTTP/1.1 \(status) \(reason)\r\n"
            + "Content-Type: \(contentType)\r\n"
            + "Content-Length: \(len)\r\n"
            + "Connection: close\r\n\r\n"
        sendRaw(header: header, body: body, on: connection)
    }

    private func sendRedirect(on connection: NWConnection, location: String) {
        let clean = location.replacingOccurrences(of: "\r", with: "").replacingOccurrences(of: "\n", with: "")
        let header = "HTTP/1.1 302 Found\r\n"
            + "Location: \(clean)\r\n"
            + "Content-Length: 0\r\n"
            + "Connection: close\r\n\r\n"
        sendRaw(header: header, body: Data(), on: connection)
    }

    private func sendRaw(header: String, body: Data, on connection: NWConnection) {
        var payload = Data(header.utf8)
        payload.append(body)
        // 携带 isComplete: true 优雅发 TCP FIN；不在 .contentProcessed 里立刻 cancel()，
        // 否则 2~6MB 大分片尚在客户端内核缓冲未读完时会触发 TCP RST（AVPlayer HLS-FASB -15514）。
        // 改为等待客户端读完并关闭连接（收到 EOF / error），辅以 5s 兜底清理防半开连接泄露。
        let closeLock = NSLock()
        var closed = false
        let closeOnce = {
            let shouldCancel = closeLock.withLock { () -> Bool in
                guard !closed else { return false }
                closed = true
                return true
            }
            if shouldCancel {
                connection.cancel()
            }
        }
        connection.send(content: payload, isComplete: true, completion: .contentProcessed { [weak self] error in
            if error != nil {
                closeOnce()
                return
            }
            let fallback = DispatchWorkItem { closeOnce() }
            self?.queue.asyncAfter(deadline: .now() + 5.0, execute: fallback)
            connection.receive(minimumIncompleteLength: 1, maximumLength: 64) { _, _, _, _ in
                fallback.cancel()
                closeOnce()
            }
        })
    }

    // MARK: - 上游 URLSession 代理（重定向头清理 + 公共视频 CDN 宽松 TLS 兼容）

    private final class UpstreamDelegate: NSObject, URLSessionTaskDelegate {
        private struct Config {
            let headers: [String: String]
            let allowInsecureTLS: Bool
        }

        private let lock = NSLock()
        private var configs: [Int: Config] = [:]

        func configure(taskId: Int, headers: [String: String], allowInsecureTLS: Bool) {
            lock.withLock {
                configs[taskId] = Config(headers: headers, allowInsecureTLS: allowInsecureTLS)
            }
        }

        func urlSession(
            _ session: URLSession,
            task: URLSessionTask,
            willPerformHTTPRedirection response: HTTPURLResponse,
            newRequest request: URLRequest,
            completionHandler: @escaping (URLRequest?) -> Void
        ) {
            let cfg = lock.withLock { configs[task.taskIdentifier] }
            guard let oldURL = task.currentRequest?.url ?? task.originalRequest?.url,
                  let newURL = request.url else {
                completionHandler(request)
                return
            }
            let headers = cfg?.headers ?? [:]
            guard PlayURLPreResolver.isAllowedRedirect(from: oldURL, to: newURL, headers: headers) else {
                completionHandler(nil)
                return
            }
            var nextReq = request
            let safeHeaders = PlayURLPreResolver.sanitizedHeaders(headers, from: oldURL, to: newURL)
            // 剥离跨主机敏感头
            if safeHeaders["Authorization"] == nil && safeHeaders["authorization"] == nil {
                nextReq.setValue(nil, forHTTPHeaderField: "Authorization")
            }
            if safeHeaders["Cookie"] == nil && safeHeaders["cookie"] == nil {
                nextReq.setValue(nil, forHTTPHeaderField: "Cookie")
            }
            // 保留 Range（用于 302 跳转后的 BYTERANGE 分片）
            if let origRange = task.originalRequest?.value(forHTTPHeaderField: "Range"),
               nextReq.value(forHTTPHeaderField: "Range") == nil {
                nextReq.setValue(origRange, forHTTPHeaderField: "Range")
            }
            completionHandler(nextReq)
        }

        func urlSession(
            _ session: URLSession,
            task: URLSessionTask,
            didReceive challenge: URLAuthenticationChallenge,
            completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void
        ) {
            let cfg = lock.withLock { configs[task.taskIdentifier] }
            guard challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust,
                  let trust = challenge.protectionSpace.serverTrust,
                  cfg?.allowInsecureTLS == true else {
                completionHandler(.performDefaultHandling, nil)
                return
            }
            // 与 mpv 的 tls-verify=no 保持一致（仅对不含认证头的公开视频分片放行自签/过期证书）
            completionHandler(.useCredential, URLCredential(trust: trust))
        }

        func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
            lock.withLock { _ = configs.removeValue(forKey: task.taskIdentifier) }
        }
    }
}

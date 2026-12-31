import CryptoKit
import Foundation
import Network
import UIKit

// MARK: - 网盘大文件本地多连接 Range 代理（已接线双引擎）
//
// 背景：用户反馈安卓版网盘（夸克/UC 等）播放可达 ~20MB/s、50GB 不卡，
// iOS 版大容量片源只有 1~2MB/s。代码审计结论（2026-12-23 线B）：
// - HLS 已有 HLSPrefetchProxy 做 4 并发分片预拉，但 isEligibleHLS 只认
//   .m3u8/hls，网盘 mp4/mkv 直链完全绕过，双引擎均为单连接顺序拉流；
// - AVPlayer 首帧 preferredForwardBufferDuration 压到 0.5s 后恢复系统默认，
//   单连接吞吐由系统与 CDN 单流限速决定，无并行；
// - mpv cache=yes、demuxer-max-bytes=64MiB、readahead 首帧 5s 后 20s，
//   仍是单条 HTTP 连接（http_persistent=0），缓冲再大也突破不了单流限速。
// 因此加速杠杆是「本地代理 + N 连接并行 Range 分片」，与安卓多连接
// 下载器同理。双引擎 load() 均经 PlaybackProxy.prepare 接入代理；
// 代理调度审计（2026-12-23 线A）发现：小块/探针读（mkv 尾部 Cues、
// seek）每次请求都 moveWindow 取消窗口外全部在途预取，当前片又与
// 预取重复拉取（无 in-flight 合并），并行退化为单连接等整片；浮层
// 速率口径亦不统一（引擎读速 vs 代理上游流入）。
// 修复：in-flight 合并、探针小 Range 快路且不抢主窗口、窗口移动
// 不再取消在途（仅主窗口远跳时修剪非 serve 合并片）、预取计划按
// 在途总数限流、代理吞吐计量统一浮层口径。线A实测校准：夸克 CDN 单连接硬封顶
// ~1.05MB/s，4/8/16 连接线性 4.15/8.21/16.59MB/s，分片大小无差异；
// 每 worker 必须独立 URLSession，单 session HTTP/2 多路复用会塌缩
// 成单连接。spider chunk lease 的上游直链经 Java 守卫捕获交棒
// （CloudUpstreamCapture），302 交棒与自有账号直链走同一入口。
// 切引擎退化单连接根因（2026-12-23 线B同片实测）：手动切引擎复用
// 同一 PlayResult 旧 lease 新建会话，再探针 bytes=0-0 时 jar chunk0
// 已缓存、不再向上游发请求，捕获槽为空快速失败（18–136ms）→ 降级
// 单连接透传 provider=unknown 约 2MB/s；冷启捕获成功时 mpv
// 28.63MB/s，引擎本身无问题。修复双防线：(1) lease 捕获结果
// 内存缓存复用（key=lease 哈希，不落盘不打日志），同 lease 切引擎
// 直接以已捕获直链+headers+__puus 重建多连接会话，不再探针旧
// lease；(2) 无缓存时探针多偏移（head→tail→64MiB）绕开 jar 已
// 缓存 chunk。复用上游首请求验活，401/403/410 失效重捕获一次。
//
// 纪律：直链与 cookie 只存内存会话，不进日志（只记 host/provider）；
// 纯本地回环，不出设备；失败降级单连接透传，不改变播放语义。

/// 网盘/媒体服务类型（策略表键）。识别只用 host 与请求头特征，
/// 不解析直链 query（可能含签名凭证）。
enum CloudProvider: String, CaseIterable {
    case quark
    case uc
    case baidu
    case pan115
    case aliyun
    case emby
    case alist
    case unknown

    static func detect(url: URL, headers: [String: String]) -> CloudProvider {
        let host = (url.host ?? "").lowercased()
        let path = url.path.lowercased()
        // 百度 P2SP 特殊 UA 是最强信号（与 PlayerEngineSelection.hasNetdiskUA 一致）。
        for (k, v) in headers where k.caseInsensitiveCompare("User-Agent") == .orderedSame {
            if v.lowercased().contains("netdisk") { return .baidu }
        }
        if host.contains("quark.cn") || host.contains("quarkdrive") { return .quark }
        if host.contains("uc.cn") || host.contains("ucdrive") { return .uc }
        if host.contains("baidupcs.com") || host.contains("pan.baidu.com") { return .baidu }
        if host.contains("115.com") || host.contains("115cdn") || host.contains("115vod") { return .pan115 }
        if host.contains("aliyundrive") || host.contains("aliyuncs.com") || host.contains("alipan") { return .aliyun }
        // Emby/Jellyfin 直出流形态：/Videos/<id>/stream
        if path.contains("/videos/") && path.contains("/stream") { return .emby }
        return .unknown
    }
}

/// 单网盘加速策略（线A实测校准）。夸克/UC 16 起步可自适应至 24，
/// 403/429 自动减半降级；未实测网盘保守 8 连接可调。
struct CloudAccelPolicy: Equatable {
    var enabled: Bool
    /// 并行连接起步数（含播放窗口当前片）。
    var connections: Int
    /// 自适应上限（实测线性区内，防风控不无限加）。
    var maxConnections: Int = 16
    /// 蜂窝/低数据模式连接数（降档省流量，不全速耗流量）。
    var cellularConnections: Int = 4
    /// 分片大小（字节）。太小请求开销大，太大首帧/seek 慢。
    var chunkBytes: Int64
    /// 播放点向前预取窗口（字节）。
    var prefetchWindowBytes: Int64
    /// 内存缓存上限（字节），超出 LRU 淘汰。
    var cacheBytes: Int
    /// 透传给上游的请求头白名单（小写）。不在表内的头不转发，
    /// 避免把无关凭证带给 CDN；Cookie/UA/Referer 是网盘直链刚需。
    var passthroughHeaders: [String]

    static let defaultPassthrough = ["user-agent", "referer", "cookie", "authorization", "accept", "accept-language"]

    static func policy(for provider: CloudProvider) -> CloudAccelPolicy {
        let mib: Int64 = 1024 * 1024
        switch provider {
        case .quark, .uc:
            // 线A实测：单连接封顶 ~1.05MB/s，16 连接 16.59MB/s 线性；
            // 50GB REMUX 平均码率 ~9.8MB/s，16 起步、自适应至 24。
            // UC 无已存账号未实测，同框架同档（标注未实测）。
            // 分片 1MiB（2026-12-27 真机调优假设，待模拟器实测）：
            // 单连接封顶 ~1.05MB/s 时 2MiB 片整片等待 ~2s，慢连接
            // 拖住顺序拼流的队头阻塞更久；1MiB 减半等待、预取窗
            // 扩到 96MiB 保管线深度（缓存 128MiB 不变，防真机内存）。
            return CloudAccelPolicy(enabled: true, connections: 16, maxConnections: 24,
                                    cellularConnections: 4, chunkBytes: 1 * mib,
                                    prefetchWindowBytes: 96 * mib, cacheBytes: 128 * 1024 * 1024,
                                    passthroughHeaders: defaultPassthrough)
        case .baidu, .pan115, .aliyun:
            // 未实测（无已存账号）：同框架保守 8 连接，百度 netdisk UA 原样透传。
            return CloudAccelPolicy(enabled: true, connections: 8, maxConnections: 16,
                                    cellularConnections: 4, chunkBytes: 2 * mib,
                                    prefetchWindowBytes: 48 * mib, cacheBytes: 128 * 1024 * 1024,
                                    passthroughHeaders: defaultPassthrough)
        case .emby, .alist:
            // 多为局域网/自建服务，单连接通常够快，2 连接避免打爆
            // 小服务器；maxConnections 同钉 2，自适应上探不越界。
            return CloudAccelPolicy(enabled: true, connections: 2, maxConnections: 2,
                                    chunkBytes: 4 * mib,
                                    prefetchWindowBytes: 32 * mib, cacheBytes: 64 * 1024 * 1024,
                                    passthroughHeaders: defaultPassthrough)
        case .unknown:
            // 未知来源不启用：普通直链单连接行为不变，避免误伤限流站点。
            return CloudAccelPolicy(enabled: false, connections: 1, chunkBytes: 2 * mib,
                                    prefetchWindowBytes: 0, cacheBytes: 0,
                                    passthroughHeaders: defaultPassthrough)
        }
    }
}

/// 网络路径档位：低数据（constrained）与蜂窝/热点
/// （expensive）分开——此前两者合并压到 4 连接，真机
/// WiFi 开低数据或走热点时恒 4 连接 ≈4MB/s（单连接封顶
/// ~1.05MB/s），与用户真机「最快 4MB/s」吻合，且日志
/// 不记档位无从诊断。现：低数据 4、蜂窝/热点 8、WiFi 全速，
/// 档位随路径实时变化（会话中途切网不钉死创建时刻档位）。
enum CloudPathKind: String, Equatable {
    case wifi
    case expensive   // 蜂窝 / 个人热点
    case constrained // 低数据模式
}

/// 连接数自适应（纯逻辑，合成时间单测）。
///
/// 根因（2026-12-27 真机 4MB/s vs 模拟器峰值 29MB/s）：
/// 旧实现只有 403/429 减半、没有上探恢复，maxConnections
/// 是死代码——真机 CDN 对并行连接更敏感，一次限流把
/// 16→8→4 后整场钉死 4 连接（≈4.2MB/s）；且在 4 连接时
/// 再遇一次 403 直接整会话降级单连接。现：
/// - 成功 streak 达标且距上次降档过冷却期 → +4 上探至档位上限；
/// - 限流减半下限 2，不再一遇 403 就降级；连续限流无成功
///   达阈值（直链过期形态）才降级单连接透传保可播。
struct CloudAdaptiveConnections: Equatable {
    private(set) var current: Int
    private var successStreak = 0
    private var consecutiveThrottles = 0
    private var lastDowngradeAt: Double?

    static let upProbeSuccessThreshold = 24
    static let upProbeStep = 4
    static let downgradeCooldown: Double = 20
    /// 突发限流合并窗（秒）：同一波并发 worker（如 16 路同时收到 429/403）
    /// 在几十至数百毫秒内并发回调时，合并为一次减半与一次波次计数，
    /// 避免一波瞬时限流直接把 24→12→6→3→2 打穿并累计 16 次永久降级单连接。
    static let throttleBurstWindow: Double = 0.8
    static let throttleDegradeThreshold = 16
    static let floor = 2

    init(current: Int) {
        self.current = max(current, 1)
    }

    /// 档位连接上限：WiFi=maxConnections，蜂窝/热点=
    /// min(max, cellular×2)，低数据=cellular。
    static func cap(policy: CloudAccelPolicy,
                    pathKind: CloudPathKind) -> Int {
        switch pathKind {
        case .wifi:
            return max(policy.maxConnections, 1)
        case .expensive:
            return max(min(policy.maxConnections,
                           policy.cellularConnections * 2), 1)
        case .constrained:
            return max(min(policy.maxConnections,
                           policy.cellularConnections), 1)
        }
    }

    /// 记一次分片成功；触发上探时返回新连接数。
    mutating func recordSuccess(now: Double, cap: Int) -> Int? {
        consecutiveThrottles = 0
        // 中途切到蜂窝/低数据：按实时 cap 收缩，不等限流。
        if current > cap {
            current = max(cap, 1)
            successStreak = 0
            return current
        }
        guard current < cap else {
            successStreak = 0
            return nil
        }
        if let lastDowngradeAt, now - lastDowngradeAt < Self.downgradeCooldown {
            return nil
        }
        successStreak += 1
        guard successStreak >= Self.upProbeSuccessThreshold else {
            return nil
        }
        successStreak = 0
        current = min(current + Self.upProbeStep, cap)
        return current
    }

    /// 记一次限流（403/429/503）：减半（下限 floor），
    /// 同一突发窗口（<0.8s）内多 worker 并发限流只计一波、只减半一次；
    /// 返回 (新连接数, 是否应整会话降级单连接)。
    mutating func recordThrottle(now: Double) -> (current: Int, shouldDegrade: Bool) {
        successStreak = 0
        if let lastDowngradeAt, now - lastDowngradeAt < Self.throttleBurstWindow {
            return (current,
                    consecutiveThrottles >= Self.throttleDegradeThreshold)
        }
        consecutiveThrottles += 1
        lastDowngradeAt = now
        if current > Self.floor {
            current = max(current / 2, Self.floor)
        }
        return (current,
                consecutiveThrottles >= Self.throttleDegradeThreshold)
    }
}

/// 字节区间（闭区间），与 HTTP Range 语义一致。
struct ByteRangeSpec: Equatable {
    var start: Int64
    var end: Int64 // inclusive
    var length: Int64 {
        guard end >= start else { return 0 }
        let (diff, subOverflow) = end.subtractingReportingOverflow(start)
        if subOverflow { return Int64.max }
        let (len, addOverflow) = diff.addingReportingOverflow(1)
        return addOverflow ? Int64.max : len
    }

    /// 解析 Range 头：bytes=a-b / bytes=a- / bytes=-b。
    /// totalSize 未知（nil）时 a- 与 -b 无法定界，返回 nil 交调用方先探测总长；
    /// totalSize 已知且 <= 0（空文件）时任何字节区间均不可满足，返回 nil。
    static func parse(header: String?, totalSize: Int64?) -> ByteRangeSpec? {
        guard let header else { return nil }
        if let total = totalSize, total <= 0 { return nil }
        let trimmed = header.trimmingCharacters(in: .whitespaces).lowercased()
        guard trimmed.hasPrefix("bytes=") else { return nil }
        let spec = trimmed.dropFirst("bytes=".count)
        // 多段 Range 播放器基本不用，只取第一段。
        let first = spec.split(separator: ",", maxSplits: 1).first.map(String.init) ?? ""
        let parts = first.split(separator: "-", omittingEmptySubsequences: false)
        guard parts.count == 2 else { return nil }
        let a = parts[0].trimmingCharacters(in: .whitespaces)
        let b = parts[1].trimmingCharacters(in: .whitespaces)
        if a.isEmpty {
            // 后缀段：最后 b 字节
            guard let suffix = Int64(b), suffix > 0, let total = totalSize, total > 0 else { return nil }
            let start: Int64 = suffix >= total ? 0 : (total - suffix)
            return ByteRangeSpec(start: start, end: total - 1)
        }
        guard let start = Int64(a), start >= 0 else { return nil }
        if b.isEmpty {
            guard let total = totalSize, total > start else { return nil }
            return ByteRangeSpec(start: start, end: total - 1)
        }
        guard let end = Int64(b), end >= start else { return nil }
        if let total = totalSize {
            guard start < total else { return nil }
            return ByteRangeSpec(start: start, end: min(end, total - 1))
        }
        return ByteRangeSpec(start: start, end: end)
    }

    var httpHeaderValue: String { "bytes=\(start)-\(end)" }

    func contentRangeHeader(totalSize: Int64) -> String {
        "bytes \(start)-\(end)/\(totalSize)"
    }

    /// 合并相邻/重叠区间（分片规划与缓存命中计算用，溢出安全）。
    static func merge(_ ranges: [ByteRangeSpec]) -> [ByteRangeSpec] {
        let sorted = ranges.filter { $0.end >= $0.start }.sorted { $0.start < $1.start }
        var out: [ByteRangeSpec] = []
        out.reserveCapacity(sorted.count)
        for r in sorted {
            if var last = out.last,
               r.start <= last.end || (last.end < Int64.max && r.start <= last.end + 1) {
                last.end = max(last.end, r.end)
                out[out.count - 1] = last
            } else {
                out.append(r)
            }
        }
        return out
    }
}

/// 跨源重定向敏感头剥离（纯逻辑，单测覆盖）。
///
/// 上游直链常 302 到 CDN 异域主机；URLSession 默认跟随重定向
/// 并原样携带自定义请求头，账号 Cookie/Authorization 会被带
/// 给重定向目标（凭据外泄面）。同源重定向保留（直链刚需），
/// 跨源（scheme/host/有效端口任一不同，含 https→http 降级）
/// 剥离 Cookie 与 Authorization，其余头（UA/Referer/Range）
/// 保留保播放语义。逐跳判定：任一跳跨源剥离后后续跳不再
/// 恢复（头已不在请求里）。
enum CloudRedirectPolicy {
    /// 敏感头名（小写）。
    static let sensitiveHeaders: Set<String> = ["cookie", "authorization"]

    static func isCrossOrigin(from: URL, to: URL) -> Bool {
        origin(of: from) != origin(of: to)
    }

    /// scheme://host:有效端口（默认端口归一，host 小写）。
    static func origin(of url: URL) -> String {
        let scheme = (url.scheme ?? "").lowercased()
        let host = (url.host ?? "").lowercased()
        let port = url.port ?? (scheme == "https" ? 443 : 80)
        return "\(scheme)://\(host):\(port)"
    }

    /// 跨源时返回剥离敏感头后的头字典，同源原样返回。
    static func sanitizedHeaders(_ headers: [String: String],
                                 from: URL, to: URL) -> [String: String] {
        guard isCrossOrigin(from: from, to: to) else { return headers }
        return headers.filter {
            !sensitiveHeaders.contains($0.key.lowercased())
        }
    }

    /// 重定向委托用：request.url 为目标地址，from 为上一跳地址。
    static func sanitizedRedirectRequest(_ request: URLRequest,
                                         from: URL) -> URLRequest {
        guard let target = request.url,
              isCrossOrigin(from: from, to: target) else {
            return request
        }
        var sanitized = request
        for name in ["Cookie", "Authorization"] {
            sanitized.setValue(nil, forHTTPHeaderField: name)
        }
        return sanitized
    }
}

/// Content-Range 校验（纯逻辑，单测覆盖）。
///
/// 206 必须与请求区间对齐才可入缓存/拼流：CDN 错位返回
/// （如忽略 Range 起点回 0 起）若只验状态码+长度，错位字节
/// 会被当作目标区间缓存，播放花屏/错位且难排查。
/// 兼容取舍：头缺失时不判死（个别 CDN 省略，206+精确长度
/// 仍作数）；头存在但解析失败或起止不符，一律拒绝。
enum CloudContentRange {
    struct Parsed: Equatable {
        var start: Int64
        var end: Int64
        /// 总长；`bytes a-b/*` 时为 nil。
        var total: Int64?
    }

    /// 解析 `bytes <start>-<end>/<total|*>`。
    static func parse(_ header: String?) -> Parsed? {
        guard let header else { return nil }
        let trimmed = header.trimmingCharacters(in: .whitespaces)
            .lowercased()
        guard trimmed.hasPrefix("bytes ") else { return nil }
        let spec = trimmed.dropFirst("bytes ".count)
        let halves = spec.split(separator: "/", omittingEmptySubsequences: false)
        guard halves.count == 2 else { return nil }
        let bounds = halves[0].split(separator: "-",
                                     omittingEmptySubsequences: false)
        guard bounds.count == 2,
              let start = Int64(bounds[0].trimmingCharacters(in: .whitespaces)),
              let end = Int64(bounds[1].trimmingCharacters(in: .whitespaces)),
              start >= 0, end >= start else { return nil }
        let totalText = halves[1].trimmingCharacters(in: .whitespaces)
        if totalText == "*" {
            return Parsed(start: start, end: end, total: nil)
        }
        guard let total = Int64(totalText), total > end else { return nil }
        return Parsed(start: start, end: end, total: total)
    }

    /// 206 响应头是否与请求区间对齐：头缺失放行（兼容），
    /// 存在则起止必须精确相等，总长已知时也必须一致。
    static func matches(header: String?, range: ByteRangeSpec,
                        totalSize: Int64? = nil) -> Bool {
        guard let header,
              !header.trimmingCharacters(in: .whitespaces).isEmpty else {
            return true
        }
        guard let parsed = parse(header) else { return false }
        guard parsed.start == range.start, parsed.end == range.end else {
            return false
        }
        if let totalSize, let total = parsed.total, total != totalSize {
            return false
        }
        return true
    }

    /// 从响应头字典取 Content-Range（键大小写不保证）。
    static func headerValue(in headers: [AnyHashable: Any]) -> String? {
        for (key, value) in headers
        where String(describing: key).lowercased() == "content-range" {
            return value as? String
        }
        return nil
    }
}

/// 分片规划纯逻辑：文件按 chunkBytes 切片，播放窗口优先。
enum CloudChunkPlanner {
    struct Chunk: Equatable {
        var index: Int
        var range: ByteRangeSpec
    }

    static func chunkIndex(forOffset offset: Int64, chunkBytes: Int64) -> Int {
        guard chunkBytes > 0, offset > 0 else { return 0 }
        let quotient = offset / chunkBytes
        return quotient > Int64(Int.max) ? Int.max : Int(quotient)
    }

    static func chunkRange(index: Int, chunkBytes: Int64, totalSize: Int64) -> ByteRangeSpec? {
        guard chunkBytes > 0, totalSize > 0, index >= 0 else { return nil }
        let (start, mulOverflow) = Int64(index).multipliedReportingOverflow(by: chunkBytes)
        guard !mulOverflow, start >= 0, start < totalSize else { return nil }
        let (endPlusOne, addOverflow) = start.addingReportingOverflow(chunkBytes)
        let boundedEndExclusive = addOverflow ? totalSize : min(endPlusOne, totalSize)
        return ByteRangeSpec(start: start, end: boundedEndExclusive - 1)
    }

    /// 规划一次预取：从播放点所在片开始，向前覆盖 windowBytes，
    /// 跳过已缓存/在途片，按距播放点由近到远排序（播放窗口优先），
    /// 最多返回 limit 片（连接数约束由调用方传入）。
    static func plan(totalSize: Int64,
                     chunkBytes: Int64,
                     playheadOffset: Int64,
                     windowBytes: Int64,
                     cached: Set<Int>,
                     inFlight: Set<Int>,
                     limit: Int) -> [Chunk] {
        guard totalSize > 0, chunkBytes > 0, limit > 0 else { return [] }
        let safePlayhead = max(playheadOffset, 0)
        let first = chunkIndex(forOffset: safePlayhead, chunkBytes: chunkBytes)
        let span = max(windowBytes, chunkBytes)
        let (sum, addOverflow) = safePlayhead.addingReportingOverflow(span)
        let windowEnd = addOverflow ? totalSize : min(sum, totalSize)
        var out: [Chunk] = []
        var idx = first
        while out.count < limit {
            guard let range = chunkRange(index: idx, chunkBytes: chunkBytes, totalSize: totalSize) else { break }
            if range.start >= windowEnd, idx > first { break }
            if !cached.contains(idx), !inFlight.contains(idx) {
                out.append(Chunk(index: idx, range: range))
            }
            if idx == Int.max { break }
            idx += 1
        }
        return out
    }

    /// 请求区间覆盖的分片下标（升序）。
    static func chunksCovering(_ range: ByteRangeSpec, chunkBytes: Int64) -> [Int] {
        guard chunkBytes > 0, range.start >= 0, range.end >= range.start else { return [] }
        let first = chunkIndex(forOffset: range.start, chunkBytes: chunkBytes)
        let last = chunkIndex(forOffset: range.end, chunkBytes: chunkBytes)
        return Array(first...last)
    }
}

/// 分片内存 LRU 缓存（字节上限，线程安全，双向链表严格 O(1) get/put/淘汰）。
final class CloudChunkCache {
    private final class Node {
        let key: Int
        var data: Data
        weak var prev: Node?
        var next: Node?

        init(key: Int, data: Data) {
            self.key = key
            self.data = data
        }
    }

    private let lock = NSLock()
    private var nodes: [Int: Node] = [:]
    private var head: Node? // 最久未使用（淘汰端）
    private var tail: Node? // 最近使用
    private var totalBytes = 0
    let maxBytes: Int

    init(maxBytes: Int) {
        self.maxBytes = max(maxBytes, 0)
    }

    deinit {
        unlinkAllLocked()
    }

    func get(_ index: Int) -> Data? {
        lock.withLock {
            guard let node = nodes[index] else { return nil }
            moveToTailLocked(node)
            return node.data
        }
    }

    func put(_ index: Int, data: Data) {
        guard maxBytes > 0, data.count <= maxBytes else { return }
        lock.withLock {
            if let existing = nodes[index] {
                totalBytes -= existing.data.count
                existing.data = data
                totalBytes += data.count
                moveToTailLocked(existing)
            } else {
                let node = Node(key: index, data: data)
                nodes[index] = node
                appendToTailLocked(node)
                totalBytes += data.count
            }
            while totalBytes > maxBytes, let victim = head {
                removeNodeLocked(victim)
                nodes.removeValue(forKey: victim.key)
                totalBytes -= victim.data.count
            }
        }
    }

    func contains(_ index: Int) -> Bool {
        lock.withLock { nodes[index] != nil }
    }

    var cachedIndices: Set<Int> {
        lock.withLock { Set(nodes.keys) }
    }

    var currentBytes: Int {
        lock.withLock { totalBytes }
    }

    func purgeAll() {
        lock.withLock {
            unlinkAllLocked()
            nodes.removeAll()
            totalBytes = 0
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

/// 代理上游流入计量（纯逻辑，合成时间可测）：记录累计流入字节样本，
/// 速率取最近窗口（默认 3s）平均，样本过期自动归零。浮层速率统一
/// 以此为准（真实流入），引擎读速仅作无代理时兜底并标注口径。
struct CloudThroughputMeter {
    private(set) var totalBytes: Int64 = 0
    private var samples: [(at: Double, bytes: Int64)] = []

    mutating func record(bytes: Int, at now: Double) {
        guard bytes > 0 else { return }
        totalBytes += Int64(bytes)
        samples.append((at: now, bytes: totalBytes))
        // 只保留窗口外最近一个基线样本，防长播样本无限增长。
        let cutoff = now - 10
        if let idx = samples.lastIndex(where: { $0.at <= cutoff }), idx > 0 {
            samples.removeFirst(idx)
        }
    }

    /// 最近 window 秒平均流入（字节/秒）。无样本或末样本已过期返回 0；
    /// 刚起步样本跨度不足时分母下限 0.5s，防首包尖峰误报。
    func rate(at now: Double, window: Double = 3) -> Double {
        guard let last = samples.last, now - last.at <= window else { return 0 }
        let baseline = samples.last(where: { $0.at <= now - window }) ?? samples.first
        guard let baseline else { return 0 }
        let bytes = totalBytes - baseline.bytes
        guard bytes > 0 else { return 0 }
        let span = min(window, max(now - baseline.at, 0.5))
        return Double(bytes) / span
    }
}

/// 探针读判定（纯逻辑）：小 Range 且远离主播放窗口（mkv 尾部 Cues、
/// moov 尾探、seek 前探）走精确子区间快路，不抢主预取窗口、不等整片；
/// 贴近主窗口的小读是顺序读，仍走分片缓存+预取。
enum CloudProbePolicy {
    static let probeMaxBytes: Int64 = 512 * 1024
    static let mainWindowToleranceBytes: Int64 = 4 * 1024 * 1024

    static func isProbe(range: ByteRangeSpec, hasRangeHeader: Bool,
                        mainPlayheadOffset: Int64?) -> Bool {
        guard hasRangeHeader, range.length <= probeMaxBytes else { return false }
        guard let main = mainPlayheadOffset else { return true }
        return abs(range.start - main) > mainWindowToleranceBytes
    }
}

/// lease 捕获结果（上游直链+请求头+__puus）：只存内存，凭据不落盘、
/// 不进日志。切引擎同 lease 复用它重建多连接会话，避免对 jar 已
/// 缓存 chunk0 的旧 lease 重复探针（捕获槽必空→降级单连接）。
struct CapturedLeaseUpstream {
    var upstreamURL: URL
    var headers: [String: String]
    var provider: CloudProvider
    var puus: String?
    var capturedAt: Date
}

/// lease 捕获内存缓存：key 为 lease 地址 SHA256 哈希（原地址含
/// spider 会话参数，不作 key 明文保存、不打日志）；TTL 到期自动
/// 失效，容量有界 LRU。进程退出即消失（直链/cookie 不落盘纪律）。
final class LeaseCaptureCache {
    static let defaultTTL: TimeInterval = 2 * 60 * 60
    static let defaultCapacity = 8

    private let lock = NSLock()
    private var store: [String: CapturedLeaseUpstream] = [:]
    private var order: [String] = [] // 最近使用在末尾
    let ttl: TimeInterval
    let capacity: Int

    init(ttl: TimeInterval = LeaseCaptureCache.defaultTTL,
         capacity: Int = LeaseCaptureCache.defaultCapacity) {
        self.ttl = ttl
        self.capacity = max(capacity, 1)
    }

    /// lease 地址哈希 key（十六进制 SHA256）；只作内存字典键。
    static func key(forLeaseURL url: URL) -> String {
        SHA256.hash(data: Data(url.absoluteString.utf8))
            .map { String(format: "%02x", $0) }.joined()
    }

    func get(_ key: String, now: Date = Date()) -> CapturedLeaseUpstream? {
        lock.withLock {
            guard let entry = store[key] else { return nil }
            if now.timeIntervalSince(entry.capturedAt) > ttl {
                store.removeValue(forKey: key)
                order.removeAll { $0 == key }
                return nil
            }
            order.removeAll { $0 == key }
            order.append(key)
            return entry
        }
    }

    func put(_ key: String, _ entry: CapturedLeaseUpstream) {
        lock.withLock {
            store[key] = entry
            order.removeAll { $0 == key }
            order.append(key)
            while store.count > capacity, let victim = order.first {
                order.removeFirst()
                store.removeValue(forKey: victim)
            }
        }
    }

    func invalidate(_ key: String) {
        lock.withLock {
            store.removeValue(forKey: key)
            order.removeAll { $0 == key }
        }
    }

    var count: Int { lock.withLock { store.count } }
}

/// lease 捕获探针计划（纯逻辑）：冷启 head 首字节即触发 jar 上游
/// 请求；旧 lease 的 chunk0 已被 jar 缓存时 head 不触发上游，依次
/// 改探 tail（后缀段，未播尾部）与 64MiB 偏移绕开已缓存 chunk。
/// 顺序不可换：head 是已实测的冷启快路，后两者只在捕获为空时兜底。
enum LeaseProbePlan {
    struct Attempt: Equatable {
        var label: String
        var rangeHeader: String
    }

    static let attempts: [Attempt] = [
        Attempt(label: "head", rangeHeader: "bytes=0-0"),
        Attempt(label: "tail", rangeHeader: "bytes=-1"),
        Attempt(label: "offset64m", rangeHeader: "bytes=67108864-67108864"),
    ]

    /// 上游验活失败是否属直链过期类（应失效缓存重捕获，而非降级）：
    /// 401/403/410 是签名/__puus 过期形态；429/503 是限流，保留缓存。
    static func isExpiredUpstreamStatus(_ status: Int) -> Bool {
        status == 401 || status == 403 || status == 410
    }
}

/// 可取消句柄抽象（单测用假实现，生产用 URLSessionDataTask 适配）。
protocol CloudFetchToken: AnyObject {
    func cancel()
}

extension URLSessionDataTask: CloudFetchToken {}

/// 预取调度状态机：窗口移动不再取消在途任务——引擎探针读与
/// seek 会在文件头尾间跳，旧实现每次请求取消窗口外全部预取，
/// 并行管线被打穿退化单连接。仅当主窗口远跳且在途超限时，
/// 由调用方 trimExcess 修剪远离新窗口且未被 serve 合并的片；
/// 在途片完成即入缓存（LRU 有界），不浪费已拉字节。
final class CloudPrefetchScheduler {
    typealias Fetch = (CloudChunkPlanner.Chunk, @escaping (Int, Data?) -> Void) -> CloudFetchToken?

    private let lock = NSLock()
    private var inFlight: [Int: CloudFetchToken] = [:]
    private(set) var generation = 0
    private(set) var window: ClosedRange<Int>?

    var inFlightIndices: Set<Int> {
        lock.withLock { Set(inFlight.keys) }
    }

    /// 移动播放窗口：只登记新窗口，不取消在途（探针/小读不打穿管线）。
    /// 返回旧窗口，供调用方判定是否主窗口远跳。
    @discardableResult
    func moveWindow(to newWindow: ClosedRange<Int>) -> ClosedRange<Int>? {
        lock.withLock {
            generation += 1
            let old = window
            window = newWindow
            return old
        }
    }

    /// 在途超限时修剪：优先取消远离当前窗口、且未被 serve 请求
    /// 合并等待的片（取消合并片会断正在服务的连接）。返回被取消片号。
    @discardableResult
    func trimExcess(maxInFlight: Int, keeping joined: Set<Int>) -> [Int] {
        // 取消动作在锁外执行：token 取消会同步触发完成回调回取本锁。
        var toCancel: [CloudFetchToken] = []
        let cancelled: [Int] = lock.withLock {
            guard inFlight.count > maxInFlight else { return [] }
            let win = window
            func distance(_ idx: Int) -> Int {
                guard let win else { return 0 }
                if win.contains(idx) { return 0 }
                return idx < win.lowerBound ? win.lowerBound - idx : idx - win.upperBound
            }
            let candidates = inFlight.keys
                .filter { !joined.contains($0) && distance($0) > 0 }
                .sorted { distance($0) > distance($1) }
            var cancelled: [Int] = []
            for idx in candidates where inFlight.count > maxInFlight {
                if let token = inFlight.removeValue(forKey: idx) {
                    toCancel.append(token)
                }
                cancelled.append(idx)
            }
            return cancelled.sorted()
        }
        toCancel.forEach { $0.cancel() }
        return cancelled
    }

    /// 按规划启动预取；已在途的跳过。完成回调恒转发（数据入缓存
    /// 由拉取层负责，窗口已移走也不丢弃已拉字节）。
    func schedule(_ chunks: [CloudChunkPlanner.Chunk],
                  fetch: Fetch,
                  onChunk: @escaping (Int, Data) -> Void) {
        for chunk in chunks {
            let already = lock.withLock { inFlight[chunk.index] != nil }
            if already { continue }
            let token = fetch(chunk) { [weak self] index, data in
                guard let self else { return }
                self.lock.withLock { self.inFlight.removeValue(forKey: index) }
                if let data {
                    onChunk(index, data)
                }
            }
            if let token {
                lock.withLock {
                    // fetch 同步完成时回调可能已清掉在途表，避免复活僵尸条目：
                    // 仅当窗口仍覆盖该片时登记（窗口外在途由拉取层合并表跟踪）。
                    if window?.contains(chunk.index) ?? true {
                        inFlight[chunk.index] = token
                    }
                }
            }
        }
    }

    func cancelAll() {
        let tokens: [CloudFetchToken] = lock.withLock {
            generation += 1
            window = nil
            let all = Array(inFlight.values)
            inFlight.removeAll()
            return all
        }
        tokens.forEach { $0.cancel() }
    }
}

// MARK: - 回环代理服务（镜像 HLSPrefetchProxy 监听模式）

/// 带字节上限的上游拉取路由：上游忽略 Range 回 200 整文件时，
/// 在响应头/数据超限的第一时间取消，绝不把几十 GB 载入内存。
private final class CappedFetchRouter: NSObject, URLSessionDataDelegate {
    struct Outcome {
        var status: Int
        var data: Data?
        var headers: [AnyHashable: Any]
        var oversized: Bool
        /// 响应 Set-Cookie 下发的 __puus（夸克/UC 直链 206 必需）。
        var puus: String?
        var errorCode: Int = 0
    }

    private struct Pending {
        var cap: Int
        var status = 0
        var headers: [AnyHashable: Any] = [:]
        var buffer = Data()
        var oversized = false
        var puus: String?
        /// 上游字节流入回调（吞吐计量；整片完成才记会让速率呈 2MiB 阶梯）。
        var onProgress: ((Int) -> Void)?
        var completion: (Outcome) -> Void
    }

    private let lock = NSLock()
    /// 键用 task 对象标识：taskIdentifier 只在单个 session 内唯一，
    /// 多 worker session 并行时必撞（验收实测定位）。
    private var pending: [ObjectIdentifier: Pending] = [:]

    func register(task: URLSessionTask, cap: Int,
                  onProgress: ((Int) -> Void)? = nil,
                  completion: @escaping (Outcome) -> Void) {
        lock.withLock {
            pending[ObjectIdentifier(task)] = Pending(cap: cap, onProgress: onProgress,
                                                      completion: completion)
        }
    }

    /// 跨源重定向剥离 Cookie/Authorization（CloudRedirectPolicy）：
    /// 直链 302 到 CDN 异域时不把账号凭据带给目标主机；
    /// 同源重定向原样保留。所有上游拉取（分片/探针/lease 探针/
    /// 降级透传）共用本 router 的 worker session，一处覆盖。
    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest,
                    completionHandler: @escaping (URLRequest?) -> Void) {
        let from = response.url ?? task.currentRequest?.url
            ?? task.originalRequest?.url
        guard let from else {
            completionHandler(request)
            return
        }
        completionHandler(
            CloudRedirectPolicy.sanitizedRedirectRequest(request, from: from))
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask,
                    didReceive response: URLResponse,
                    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        let http = response as? HTTPURLResponse
        var cancel = false
        lock.withLock {
            guard var p = pending[ObjectIdentifier(dataTask)] else { return }
            p.status = http?.statusCode ?? 0
            p.headers = http?.allHeaderFields ?? [:]
            if let raw = http?.value(forHTTPHeaderField: "Set-Cookie"),
               let pair = CloudRangeProxy.extractPuus(fromSetCookie: raw) {
                p.puus = pair
            }
            // 声明长度已超上限（如忽略 Range 回整文件）：直接取消。
            if response.expectedContentLength > Int64(p.cap) {
                p.oversized = true
                cancel = true
            }
            pending[ObjectIdentifier(dataTask)] = p
        }
        completionHandler(cancel ? .cancel : .allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        var cancel = false
        var progress: ((Int) -> Void)?
        lock.withLock {
            guard var p = pending[ObjectIdentifier(dataTask)] else { return }
            progress = p.onProgress
            if p.buffer.count + data.count > p.cap {
                p.oversized = true
                cancel = true
            } else {
                p.buffer.append(data)
            }
            pending[ObjectIdentifier(dataTask)] = p
        }
        // 流入计量在锁外回调（回调取会话锁，防嵌套死锁）；超限字节
        // 同样真实流过上游，计入口径如实。
        progress?(data.count)
        if cancel { dataTask.cancel() }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        let finished: Pending? = lock.withLock { pending.removeValue(forKey: ObjectIdentifier(task)) }
        guard let finished else { return }
        let status = finished.status != 0
            ? finished.status
            : ((task.response as? HTTPURLResponse)?.statusCode ?? 0)
        finished.completion(Outcome(
            status: status,
            data: finished.oversized ? nil : finished.buffer,
            headers: finished.headers,
            oversized: finished.oversized,
            puus: finished.puus,
            errorCode: (error as? URLError)?.code.rawValue ?? 0))
    }
}

final class CloudRangeProxy {
    static let shared = CloudRangeProxy()
    private static let maxActiveSessions = 4

    private final class Session {
        let id: String
        var upstreamURL: URL
        var headers: [String: String]
        var provider: CloudProvider
        var policy: CloudAccelPolicy
        /// spider chunk lease 地址。捕获成功后仍保留（仅内存），供
        /// 复用上游过期（401/403/410）时失效重捕获；上游拉取只用
        /// upstreamURL，保留 lease 不影响多连接路径。
        var leaseURL: URL?
        var leaseResolved = false
        /// lease 哈希 key（捕获缓存键；不打日志）。
        var leaseKeyHash: String?
        /// 本会话上游来自捕获缓存复用（切引擎同 lease，未探针）。
        var captureReused = false
        /// 复用/捕获上游验活失败后已重捕获一次（防循环重捕获）。
        var recaptureAttempted = false
        /// 降级原因（日志如实标注 provider/conns=1/reason）。
        var degradedReason: String?
        var degradedLogged = false
        var lastUpstreamStatus = 0
        let createdAt = Date()
        var cache: CloudChunkCache
        let scheduler = CloudPrefetchScheduler()
        let lock = NSLock()
        var cancelled = false
        var totalSize: Int64?
        var contentType = "application/octet-stream"
        /// 上游不支持 Range / 限流时降级单连接透传（仍走代理保请求头）。
        var degraded = false
        /// 当前连接数（与 adaptive.current 同步镜像，
        /// 403/429 减半、健康 streak 上探恢复）。
        var currentConnections: Int
        var adaptive: CloudAdaptiveConnections
        var downgrades = 0
        var capturedPuus: String?
        var bytesFetched: Int64 = 0
        var fetchStartedAt: Date?
        var lastThroughputLogAt: Date?
        /// 上游流入计量（浮层速率统一口径）。
        var meter = CloudThroughputMeter()
        /// 正在服务的回环连接数 / 最近服务时刻（会话淘汰保护在播会话）。
        var activeServeCount = 0
        var lastServedAt = Date()
        /// 主播放窗口（顺序流）位置；探针读不更新它。
        var mainPlayheadOffset: Int64?
        var mainTotalSize: Int64?
        /// 分片拉取合并表：同片并发请求（serve 当前片 + 预取）只拉
        /// 一份上游，其余合并等待，杜绝重复拉取抢连接。
        var chunkFetches: [Int: ChunkFetch] = [:]

        final class ChunkFetch {
            let index: Int
            init(index: Int) { self.index = index }
            var token: CloudFetchToken?
            var completions: [(Int, Data?) -> Void] = []
            var joinedByServe = false
        }

        init(id: String, upstreamURL: URL, headers: [String: String],
             provider: CloudProvider, policy: CloudAccelPolicy, leaseURL: URL? = nil) {
            self.id = id
            self.upstreamURL = upstreamURL
            self.headers = headers
            self.provider = provider
            self.policy = policy
            self.leaseURL = leaseURL
            self.cache = CloudChunkCache(maxBytes: policy.cacheBytes)
            self.currentConnections = policy.connections
            self.adaptive = CloudAdaptiveConnections(
                current: policy.connections)
        }
    }

    private let stateLock = NSLock()
    /// lease 捕获槽是 jar 内全局单槽：clear→探针→read 必须串行，
    /// 否则双会话（切引擎/竞速/预缓冲）交错会读到对方上游串台。
    private let leaseResolveLock = NSLock()
    /// lease 捕获结果内存缓存（切引擎复用；不落盘、不打日志）。
    let leaseCaptureCache = LeaseCaptureCache()
    private let queue = DispatchQueue(label: "app.marcomovie.cloud-range-proxy", qos: .userInitiated)
    private var listener: NWListener?
    private var boundPort: UInt16 = 0
    private var sessions: [String: Session] = [:]
    private var memoryWarningObserver: NSObjectProtocol?

    private let fetchRouter = CappedFetchRouter()
    /// 每 worker 独立 URLSession 池：单 session HTTP/2 多路复用会塌缩
    /// 成单连接（线A实测），独立 session 才能真并行。每 session 限
    /// 1 连接/host，池大小按需扩到策略上限。
    private var workerSessions: [URLSession] = []
    private var workerCounter = 0

    private func nextWorkerSession(maxWorkers: Int) -> URLSession {
        stateLock.withLock {
            let want = max(1, min(maxWorkers, 32))
            while workerSessions.count < want {
                let cfg = URLSessionConfiguration.ephemeral
                cfg.httpMaximumConnectionsPerHost = 1
                cfg.timeoutIntervalForRequest = 20
                cfg.timeoutIntervalForResource = 120
                cfg.waitsForConnectivity = false
                cfg.requestCachePolicy = .reloadIgnoringLocalCacheData
                cfg.httpShouldSetCookies = false
                cfg.urlCache = nil
                workerSessions.append(URLSession(configuration: cfg,
                                                 delegate: fetchRouter, delegateQueue: nil))
            }
            workerCounter += 1
            return workerSessions[workerCounter % workerSessions.count]
        }
    }

    init() {
        memoryWarningObserver = NotificationCenter.default.addObserver(
            forName: UIApplication.didReceiveMemoryWarningNotification,
            object: nil, queue: nil
        ) { [weak self] _ in
            guard let self else { return }
            let all = self.stateLock.withLock { Array(self.sessions.values) }
            for s in all { s.cache.purgeAll() }
            AppLogger.shared.log("PLAYER", "收到内存告警，已清空网盘代理分片缓存")
        }
    }

    deinit {
        if let memoryWarningObserver {
            NotificationCenter.default.removeObserver(memoryWarningObserver)
        }
        listener?.cancel()
        workerSessions.forEach { $0.invalidateAndCancel() }
    }

    // MARK: 对外接口（接线时双引擎统一调用，形态对齐 HLSPrefetchProxy）

    /// 是否适合接入：远端 http(s) 非 HLS 直链 + 策略启用。
    static func isEligible(result: PlayResult, provider: CloudProvider? = nil) -> Bool {
        guard let url = URL(string: result.url),
              let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              let host = url.host?.lowercased(), !host.isEmpty,
              host != "127.0.0.1", host != "localhost", host != "::1" else {
            return false
        }
        if HLSPrefetchProxy.isEligibleHLS(result: result) { return false }
        let p = provider ?? CloudProvider.detect(url: url, headers: result.headers)
        return CloudAccelPolicy.policy(for: p).enabled
    }

    /// spider chunk lease：回环 /chunk?id=…&thread=N，上游在 jar 内存，
    /// 需探针触发后经 Java 守卫捕获交棒（见 resolveLeaseIfNeeded）。
    static func isChunkLease(_ url: URL) -> Bool {
        guard let host = url.host?.lowercased(),
              host == "127.0.0.1" || host == "localhost" else { return false }
        return url.path == "/chunk"
    }

    static func isChunkLeaseResult(_ result: PlayResult) -> Bool {
        guard let url = URL(string: result.url) else { return false }
        return isChunkLease(url)
    }

    /// 从 Set-Cookie 原文提取 __puus=name=value 对。
    static func extractPuus(fromSetCookie raw: String) -> String? {
        guard let range = raw.range(of: "__puus=") else { return nil }
        let rest = raw[range.lowerBound...]
        let pair = rest.split(separator: ";").first.map(String.init) ?? String(rest)
        let trimmed = pair.trimmingCharacters(in: .whitespaces)
        return trimmed.count > "__puus=".count ? trimmed : nil
    }

    /// 从 Cookie 头提取 __puus 对（账号 cookie 里可能已含）。
    static func extractPuus(fromCookieHeader header: String) -> String? {
        for part in header.split(separator: ";") {
            let pair = part.trimmingCharacters(in: .whitespaces)
            if pair.hasPrefix("__puus="), pair.count > "__puus=".count {
                return pair
            }
        }
        return nil
    }

    /// 起步连接数按当前路径档位压档；maxConnections 不钉死
    /// （旧实现创建时刻蜂窝就把上限钉 4，中途切回 WiFi 也
    /// 永远 4 连接）。上限由自适应按实时档位 cap 计算，
    /// 切网后成功 streak 触发上探恢复。
    static func effectivePolicy(_ policy: CloudAccelPolicy,
                                pathKind: CloudPathKind) -> CloudAccelPolicy {
        var p = policy
        p.connections = min(p.connections,
                            CloudAdaptiveConnections.cap(
                                policy: policy, pathKind: pathKind))
        return p
    }

    /// 兼容旧调用/单测的布尔形态（true 按低数据档）。
    static func effectivePolicy(_ policy: CloudAccelPolicy,
                                expensiveOrConstrained: Bool) -> CloudAccelPolicy {
        effectivePolicy(policy,
                        pathKind: expensiveOrConstrained ? .constrained : .wifi)
    }

    /// 回环 URL 扩展名：format 提示优先（lease 无后缀时唯一线索），
    /// 其次直链后缀，白名单外回退 mp4。扩展名只影响引擎容器嗅探，
    /// mpv 按内容探测，AV 按扩展名判定（不支持容器已在选引擎层拦截）。
    static func playbackExtension(format: String?, url: URL?) -> String {
        let known: Set<String> = ["mp4", "mkv", "mov", "m4v", "ts", "m2ts",
                                  "flv", "avi", "webm", "wmv", "mpg", "mpeg"]
        let fmt = (format ?? "").lowercased()
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if known.contains(fmt) { return fmt }
        if fmt.contains("matroska") { return "mkv" }
        if fmt.contains("mp4") { return "mp4" }
        let ext = url?.pathExtension.lowercased() ?? ""
        return known.contains(ext) ? ext : "mp4"
    }

    func preparePlaybackURL(for result: PlayResult,
                            provider: CloudProvider? = nil,
                            enabled: Bool = true) -> (urlString: String, sessionId: String?) {
        guard enabled, let url = URL(string: result.url) else {
            return (result.url, nil)
        }
        // chunk lease：同 lease 已捕获过（切引擎/重进）直接复用
        // 直链+headers+__puus 重建多连接会话，不再探针旧 lease
        // （jar chunk0 已缓存，探针必空→降级单连接，线B实测）。
        // 无缓存先建会话，serve 时探针捕获交棒；捕获失败降级
        // lease 单连接透传（旧行为不回退）。
        if Self.isChunkLease(url) {
            guard let port = ensureStarted() else { return (result.url, nil) }
            let leaseKey = LeaseCaptureCache.key(forLeaseURL: url)
            if let cached = leaseCaptureCache.get(leaseKey) {
                let policy = Self.effectivePolicy(
                    CloudAccelPolicy.policy(for: cached.provider),
                    pathKind: NetworkPathGate.shared.pathKind)
                let sid = makeSession(upstreamURL: cached.upstreamURL,
                                      headers: cached.headers.filter {
                                          policy.passthroughHeaders.contains($0.key.lowercased())
                                      },
                                      provider: cached.provider,
                                      policy: policy, leaseURL: url)
                if let session = lookup(sid) {
                    session.lock.withLock {
                        session.leaseResolved = true
                        session.leaseKeyHash = leaseKey
                        session.captureReused = true
                        session.capturedPuus = cached.puus
                        // totalSize 故意不复用：首 serve 探总长即验活，
                        // 直链过期 401/403/410 时失效重捕获（见 serve）。
                    }
                }
                let age = Int(Date().timeIntervalSince(cached.capturedAt))
                AppLogger.shared.log("PLAYER",
                    "网盘 lease 捕获复用 sid=\(sid) provider=\(cached.provider.rawValue) host=\(cached.upstreamURL.host ?? "-") conns=\(policy.connections) cacheAgeSec=\(age) capture=reused")
                let ext = Self.playbackExtension(format: result.format, url: nil)
                return ("http://127.0.0.1:\(port)/cloud/\(sid)/stream.\(ext)", sid)
            }
            let policy = Self.effectivePolicy(
                CloudAccelPolicy.policy(for: .quark),
                pathKind: NetworkPathGate.shared.pathKind)
            let sid = makeSession(upstreamURL: url, headers: result.headers,
                                  provider: .unknown, policy: policy, leaseURL: url)
            if let session = lookup(sid) {
                session.lock.withLock { session.leaseKeyHash = leaseKey }
            }
            AppLogger.shared.log("PLAYER",
                "网盘 lease 交棒会话就绪 sid=\(sid) targetConns=\(policy.connections) capture=pending")
            let ext = Self.playbackExtension(format: result.format, url: nil)
            return ("http://127.0.0.1:\(port)/cloud/\(sid)/stream.\(ext)", sid)
        }
        guard Self.isEligible(result: result, provider: provider),
              let port = ensureStarted() else {
            return (result.url, nil)
        }
        let p = provider ?? CloudProvider.detect(url: url, headers: result.headers)
        let policy = Self.effectivePolicy(
            CloudAccelPolicy.policy(for: p),
            pathKind: NetworkPathGate.shared.pathKind)
        let filtered = result.headers.filter {
            policy.passthroughHeaders.contains($0.key.lowercased())
        }
        let sid = makeSession(upstreamURL: url, headers: filtered, provider: p, policy: policy)
        let ext = Self.playbackExtension(format: result.format, url: url)
        // 只记 provider/host/连接数，绝不记直链与请求头。
        AppLogger.shared.log("PLAYER",
            "网盘多连接代理就绪 sid=\(sid) provider=\(p.rawValue) host=\(url.host ?? "-") conns=\(policy.connections) chunk=\(policy.chunkBytes / 1024 / 1024)MiB")
        return ("http://127.0.0.1:\(port)/cloud/\(sid)/stream.\(ext)", sid)
    }

    private func makeSession(upstreamURL: URL, headers: [String: String],
                             provider: CloudProvider, policy: CloudAccelPolicy,
                             leaseURL: URL? = nil) -> String {
        let sid = String(UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(16)).lowercased()
        let session = Session(id: sid, upstreamURL: upstreamURL, headers: headers,
                              provider: provider, policy: policy, leaseURL: leaseURL)
        let evicted: [Session] = stateLock.withLock {
            var dropped: [Session] = []
            // 淘汰只选空闲会话（无在服务连接且 60s 未服务）：切引擎/
            // 竞速/预缓冲并存时旧实现按创建时间淘汰可能误杀在播会话，
            // 其回环 URL 随即 404。无空闲可淘汰时允许暂时超限，
            // 硬上限 8 防无限堆积。
            while sessions.count >= Self.maxActiveSessions {
                let now = Date()
                let idle = sessions.values.filter { candidate in
                    candidate.lock.withLock {
                        candidate.activeServeCount == 0
                            && now.timeIntervalSince(candidate.lastServedAt) > 60
                    }
                }
                let victim = idle.min(by: { $0.createdAt < $1.createdAt })
                    ?? (sessions.count >= 8
                        ? sessions.values.min(by: { $0.createdAt < $1.createdAt })
                        : nil)
                guard let victim,
                      let old = sessions.removeValue(forKey: victim.id) else { break }
                dropped.append(old)
            }
            sessions[sid] = session
            return dropped
        }
        for old in evicted { teardown(old) }
        return sid
    }

    /// 302 交棒入口（NativeMediaProxyServer /register）：网盘直链直接
    /// 注册多连接会话，返回回环 URL；非网盘/未启用返回 nil 走单连接。
    func registerUpstream(url: URL, headers: [String: String]) -> String? {
        guard AppStore.shared.settings.cloudAccelEnabled else { return nil }
        let provider = CloudProvider.detect(url: url, headers: headers)
        let policy = Self.effectivePolicy(
            CloudAccelPolicy.policy(for: provider),
            pathKind: NetworkPathGate.shared.pathKind)
        guard policy.enabled, let port = ensureStarted() else { return nil }
        let filtered = headers.filter {
            policy.passthroughHeaders.contains($0.key.lowercased())
        }
        let sid = makeSession(upstreamURL: url, headers: filtered,
                              provider: provider, policy: policy)
        let ext = Self.playbackExtension(format: nil, url: url)
        AppLogger.shared.log("PLAYER",
            "网盘 302 交棒多连接 sid=\(sid) provider=\(provider.rawValue) host=\(url.host ?? "-") conns=\(policy.connections)")
        return "http://127.0.0.1:\(port)/cloud/\(sid)/stream.\(ext)"
    }

    func cancelSession(_ sessionId: String?) {
        guard let sessionId, !sessionId.isEmpty else { return }
        let removed: Session? = stateLock.withLock { sessions.removeValue(forKey: sessionId) }
        if let removed { teardown(removed) }
    }

    /// 会话最近窗口上游流入速率（字节/秒）；无会话/无流入返回 nil，
    /// 调用方回退引擎读速并标注口径。
    func throughput(sessionId: String?) -> Double? {
        guard let sessionId, let session = lookup(sessionId) else { return nil }
        let rate = session.lock.withLock {
            session.meter.rate(at: ProcessInfo.processInfo.systemUptime)
        }
        return rate > 0 ? rate : nil
    }

    /// 解析回环云盘 URL 中的会话 id（302 交棒注册的 URL 形态
    /// http://127.0.0.1:<port>/cloud/<sid>/stream.<ext>）。
    static func cloudSessionId(fromLoopbackURL urlString: String) -> String? {
        guard let url = URL(string: urlString),
              let host = url.host?.lowercased(),
              host == "127.0.0.1" || host == "localhost" else { return nil }
        let comps = url.path.split(separator: "/").map(String.init)
        guard comps.count == 3, comps[0] == "cloud", !comps[1].isEmpty else {
            return nil
        }
        return comps[1]
    }

    /// 克隆既有会话（302 交棒 URL 被引擎 load 时采用）：新会话独立
    /// 生命周期，旧会话由旧引擎 stop/cancel 回收，两者不串扰；
    /// 上游/请求头/策略/已捕获 __puus/总长复制，分片缓存不共享。
    /// 源会话已不存在返回 nil。
    func cloneSession(_ sessionId: String) -> (urlString: String, sessionId: String)? {
        guard let source = lookup(sessionId),
              let port = ensureStarted() else { return nil }
        let snapshot = source.lock.withLock {
            (upstream: source.upstreamURL, headers: source.headers,
             provider: source.provider, policy: source.policy,
             leaseURL: source.leaseURL, leaseResolved: source.leaseResolved,
             puus: source.capturedPuus, total: source.totalSize,
             contentType: source.contentType, degraded: source.degraded,
             leaseKeyHash: source.leaseKeyHash,
             captureReused: source.captureReused,
             degradedReason: source.degradedReason,
             currentConnections: source.currentConnections,
             adaptive: source.adaptive)
        }
        let sid = makeSession(upstreamURL: snapshot.upstream,
                              headers: snapshot.headers,
                              provider: snapshot.provider,
                              policy: snapshot.policy,
                              leaseURL: snapshot.leaseURL)
        if let clone = lookup(sid) {
            clone.lock.withLock {
                clone.leaseResolved = snapshot.leaseResolved
                clone.capturedPuus = snapshot.puus
                clone.totalSize = snapshot.total
                clone.contentType = snapshot.contentType
                clone.degraded = snapshot.degraded
                clone.leaseKeyHash = snapshot.leaseKeyHash
                clone.captureReused = snapshot.captureReused
                clone.degradedReason = snapshot.degradedReason
                clone.currentConnections = snapshot.degraded
                    ? 1 : snapshot.currentConnections
                clone.adaptive = snapshot.adaptive
            }
        }
        let ext = Self.playbackExtension(format: nil, url: snapshot.upstream)
        AppLogger.shared.log("PLAYER",
            "网盘会话采用克隆 sid=\(sid) provider=\(snapshot.provider.rawValue) conns=\(snapshot.degraded ? 1 : snapshot.currentConnections)\(snapshot.degraded ? " degradedReason=\(snapshot.degradedReason ?? "unknown")" : "")")
        return ("http://127.0.0.1:\(port)/cloud/\(sid)/stream.\(ext)", sid)
    }

    /// 当前活跃会话数（单测/诊断用，不含任何直链信息）。
    var activeSessionCount: Int {
        stateLock.withLock { sessions.count }
    }

    /// 会话诊断快照（单测/验收用）：只含 provider/连接数/降级与
    /// 复用标记，不含直链、lease 地址与请求头。
    struct SessionDiagnostics: Equatable {
        var provider: String
        var connections: Int
        var degraded: Bool
        var degradedReason: String?
        var captureReused: Bool
        var leaseResolved: Bool
    }

    func sessionDiagnostics(_ sessionId: String?) -> SessionDiagnostics? {
        guard let sessionId, let session = lookup(sessionId) else { return nil }
        return session.lock.withLock {
            SessionDiagnostics(
                provider: session.provider.rawValue,
                connections: session.degraded ? 1 : session.currentConnections,
                degraded: session.degraded,
                degradedReason: session.degradedReason,
                captureReused: session.captureReused,
                leaseResolved: session.leaseResolved)
        }
    }

    private func teardown(_ session: Session) {
        let fetches: [Session.ChunkFetch] = session.lock.withLock {
            session.cancelled = true
            let all = Array(session.chunkFetches.values)
            session.chunkFetches.removeAll()
            return all
        }
        // 先断合并等待者（serve 连接随即关闭），再取消上游任务；
        // 回调在锁外触发防嵌套死锁。
        for fetch in fetches {
            fetch.token?.cancel()
            let completions = fetch.completions
            fetch.completions = []
            for completion in completions {
                completion(fetch.index, nil)
            }
        }
        session.scheduler.cancelAll()
        session.cache.purgeAll()
    }

    private func lookup(_ sid: String) -> Session? {
        stateLock.withLock { sessions[sid] }
    }

    // MARK: 监听（与 HLS 代理同构，后台回收后自愈重建）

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
            if !signaled { signaled = true; ready.signal() }
        }
        newListener.stateUpdateHandler = { [weak self] state in
            switch state {
            case .ready:
                if let port = newListener.port?.rawValue, port > 0 {
                    resolvedPort = port
                    self?.stateLock.withLock {
                        if self?.listener === newListener { self?.boundPort = port }
                    }
                }
                signalOnce()
            case .failed, .cancelled:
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
        let already: Int? = stateLock.withLock {
            if boundPort > 0, listener != nil { return Int(boundPort) }
            listener = newListener
            return nil
        }
        if let already {
            newListener.cancel()
            return already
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

    // MARK: HTTP 路由

    private func handleConnection(_ connection: NWConnection) {
        connection.start(queue: queue)
        receiveRequest(on: connection, buffer: Data())
    }

    private func receiveRequest(on connection: NWConnection, buffer: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 32_768) { [weak self] data, _, isComplete, error in
            guard let self else { connection.cancel(); return }
            if error != nil { connection.cancel(); return }
            var acc = buffer
            if let data { acc.append(data) }
            if acc.count > 64 * 1024 {
                self.sendSimple(on: connection, status: 431)
                return
            }
            if let sep = acc.range(of: Data("\r\n\r\n".utf8)) {
                let head = Data(acc[..<sep.lowerBound])
                // 请求处理含同步上游等待，放到独立队列不堵监听队列。
                DispatchQueue.global(qos: .userInitiated).async {
                    self.dispatch(headData: head, on: connection)
                }
                return
            }
            if isComplete { connection.cancel(); return }
            self.receiveRequest(on: connection, buffer: acc)
        }
    }

    private func dispatch(headData: Data, on connection: NWConnection) {
        guard let text = String(data: headData, encoding: .isoLatin1) else {
            sendSimple(on: connection, status: 400); return
        }
        let lines = text.components(separatedBy: "\r\n")
        guard let first = lines.first else { sendSimple(on: connection, status: 400); return }
        let parts = first.split(separator: " ")
        guard parts.count >= 2 else { sendSimple(on: connection, status: 400); return }
        let method = String(parts[0]).uppercased()
        guard method == "GET" || method == "HEAD" else {
            sendSimple(on: connection, status: 405); return
        }
        var reqHeaders: [String: String] = [:]
        for line in lines.dropFirst() {
            guard let colon = line.firstIndex(of: ":") else { continue }
            let k = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
            let v = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            reqHeaders[k] = v
        }
        let pathOnly = String(parts[1]).split(separator: "?", maxSplits: 1).first.map(String.init) ?? ""
        let comps = pathOnly.split(separator: "/").map(String.init)
        guard comps.count == 3, comps[0] == "cloud", let session = lookup(comps[1]),
              !session.lock.withLock({ session.cancelled }) else {
            sendSimple(on: connection, status: 404); return
        }
        serve(session: session, rangeHeader: reqHeaders["range"],
              headOnly: method == "HEAD", on: connection)
    }

    // MARK: 上游请求

    private func upstreamRequest(session: Session, range: ByteRangeSpec?) -> URLRequest {
        let (upstream, headers, provider, puus) = session.lock.withLock {
            (session.upstreamURL, session.headers, session.provider, session.capturedPuus)
        }
        var req = URLRequest(url: upstream)
        req.cachePolicy = .reloadIgnoringLocalCacheData
        for (k, v) in headers {
            // 夸克/UC：账号 cookie 带头请求直链 412，只回放 __puus
            // （下载接口 Set-Cookie 下发，线A实测）。
            if k.caseInsensitiveCompare("Cookie") == .orderedSame,
               provider == .quark || provider == .uc {
                if let puus {
                    req.setValue(puus, forHTTPHeaderField: "Cookie")
                } else if let only = Self.extractPuus(fromCookieHeader: v) {
                    req.setValue(only, forHTTPHeaderField: "Cookie")
                }
                continue
            }
            req.setValue(v, forHTTPHeaderField: k)
        }
        if (provider == .quark || provider == .uc), let puus,
           req.value(forHTTPHeaderField: "Cookie") == nil {
            req.setValue(puus, forHTTPHeaderField: "Cookie")
        }
        if req.value(forHTTPHeaderField: "User-Agent") == nil {
            req.setValue("Mozilla/5.0 (iPhone; CPU iPhone OS 18_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.0 Mobile/15E148 Safari/604.1",
                         forHTTPHeaderField: "User-Agent")
        }
        if let range { req.setValue(range.httpHeaderValue, forHTTPHeaderField: "Range") }
        return req
    }

    /// 把捕获结果装入会话并写内存缓存（同 lease 切引擎复用）。
    /// leaseURL 保留供过期重捕获；totalSize 清空，首 serve 探
    /// 总长即对上游验活。调用方须持有 leaseResolveLock 或会话
    /// 尚未对外服务（prepare 复用路径在 makeSession 后直写）。
    private func applyCaptured(session: Session,
                               captured: CapturedLeaseUpstream,
                               source: String) {
        let policy = Self.effectivePolicy(
            CloudAccelPolicy.policy(for: captured.provider),
            pathKind: NetworkPathGate.shared.pathKind)
        session.lock.withLock {
            session.upstreamURL = captured.upstreamURL
            session.headers = captured.headers.filter {
                policy.passthroughHeaders.contains($0.key.lowercased())
            }
            session.provider = captured.provider
            session.policy = policy
            session.currentConnections = policy.connections
            session.adaptive = CloudAdaptiveConnections(
                current: policy.connections)
            session.cache = CloudChunkCache(maxBytes: policy.cacheBytes)
            if let puus = captured.puus, !puus.isEmpty {
                session.capturedPuus = puus
            }
            session.leaseResolved = true
            session.degraded = false
            session.degradedReason = nil
            session.totalSize = nil
        }
        if let key = session.lock.withLock({ session.leaseKeyHash }) {
            leaseCaptureCache.put(key, captured)
        }
        let puusPresent = session.lock.withLock { session.capturedPuus != nil }
        AppLogger.shared.log("PLAYER",
            "网盘 lease 交棒成功 provider=\(captured.provider.rawValue) host=\(captured.upstreamURL.host ?? "-") conns=\(policy.connections) puus=\(puusPresent) capture=\(source)")
    }

    /// 读 Java 捕获槽；无捕获/解析失败返回 nil。直链与请求头
    /// 只进内存会话，绝不打日志。
    private func readCaptureSlot(runtime: NativeJvmRuntime) -> CapturedLeaseUpstream? {
        guard let text = runtime.cloudCapture(action: "read"),
              let data = text.data(using: .utf8),
              let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let urlText = obj["url"] as? String,
              let upstream = URL(string: urlText),
              upstream.host != nil else {
            return nil
        }
        let provider = CloudProvider(rawValue: obj["provider"] as? String ?? "")
            ?? CloudProvider.detect(url: upstream, headers: [:])
        let rawHeaders = obj["headers"] as? [String: Any] ?? [:]
        var headers: [String: String] = [:]
        for (k, v) in rawHeaders {
            if let value = v as? String, !value.isEmpty { headers[k] = value }
        }
        let puus = (obj["puus"] as? String).flatMap { $0.isEmpty ? nil : $0 }
        return CapturedLeaseUpstream(upstreamURL: upstream, headers: headers,
                                     provider: provider, puus: puus,
                                     capturedAt: Date())
    }

    /// 单次 lease 探针：带字节上限拉取（jar 若忽略 Range 回整
    /// chunk/整文件，超限即取消不载入内存；捕获在 jar 发起上游
    /// 请求时已发生，取消探针体不影响捕获槽）。返回 HTTP 状态。
    private func probeLease(_ lease: URL, rangeHeader: String) -> Int {
        var probe = URLRequest(url: lease)
        probe.setValue(rangeHeader, forHTTPHeaderField: "Range")
        probe.timeoutInterval = 15
        let sem = DispatchSemaphore(value: 0)
        var status = 0
        let task = nextWorkerSession(maxWorkers: 1).dataTask(with: probe)
        fetchRouter.register(task: task, cap: 4 * 1024 * 1024) { outcome in
            status = outcome.status
            sem.signal()
        }
        task.resume()
        if sem.wait(timeout: .now() + 16) == .timedOut {
            task.cancel()
            _ = sem.wait(timeout: .now() + 2)
        }
        return status
    }

    /// lease 交棒：优先复用同 lease 已捕获结果（切引擎不探针旧
    /// lease）；无缓存才清捕获槽→多偏移探针触发 jar 上游请求→
    /// 读槽交棒多连接。全部探针捕获为空才降级 lease 单连接透传，
    /// 日志如实标 provider=unknown conns=1 与降级原因。
    private func resolveLeaseIfNeeded(session: Session) {
        // 捕获槽全局单槽串行化；同会话并发 serve 也在此等交棒完成，
        // 不拿未交棒的 lease 地址抢先探测。探针只打 jar lease 服务，
        // 不回调本代理，无死锁环。
        leaseResolveLock.lock()
        defer { leaseResolveLock.unlock() }
        if session.lock.withLock({ session.cancelled }) { return }
        let (lease, alreadyResolved, leaseKey): (URL?, Bool, String?) =
            session.lock.withLock {
                (session.leaseURL, session.leaseResolved, session.leaseKeyHash)
            }
        if alreadyResolved { return }
        guard let lease else { return }
        // 双会话竞速/切引擎交错时，另一会话可能刚捕获同 lease：
        // 复用其结果，不再探针（prepare 时未命中、serve 时命中）。
        if let leaseKey, let cached = leaseCaptureCache.get(leaseKey) {
            session.lock.withLock { session.captureReused = true }
            applyCaptured(session: session, captured: cached, source: "reused")
            return
        }
        let runtime = NativeJvmRuntime()
        var attemptsLog: [String] = []
        for attempt in LeaseProbePlan.attempts {
            _ = runtime.cloudCapture(action: "clear")
            let started = Date()
            let status = probeLease(lease, rangeHeader: attempt.rangeHeader)
            let elapsedMs = Int(Date().timeIntervalSince(started) * 1000)
            if let captured = readCaptureSlot(runtime: runtime) {
                attemptsLog.append("\(attempt.label):hit/\(elapsedMs)ms")
                AppLogger.shared.log("PLAYER",
                    "网盘 lease 探针捕获 probe=\(attemptsLog.joined(separator: ","))")
                applyCaptured(session: session, captured: captured,
                              source: "probe-\(attempt.label)")
                return
            }
            attemptsLog.append("\(attempt.label):miss/\(status)/\(elapsedMs)ms")
        }
        session.lock.withLock {
            session.leaseResolved = true
            session.degraded = true
            session.degradedReason = "lease-capture-failed"
            session.currentConnections = 1
            // 降级透传目标回到 lease 本身：重捕获失败时 upstream
            // 仍是已过期直链，透传它必失败；lease 单连接至少能播。
            session.upstreamURL = lease
            session.provider = .unknown
        }
        AppLogger.shared.log("PLAYER",
            "网盘 lease 捕获上游失败，降级 lease 单连接透传 provider=unknown conns=1 reason=lease-capture-failed probe=\(attemptsLog.joined(separator: ","))")
    }

    /// 复用/捕获上游验活失败（401/403/410 直链过期）时失效缓存
    /// 并经 lease 多偏移探针重捕获一次；重捕获仍失败保持降级。
    /// 返回是否已换上新上游（调用方随后重探总长）。
    private func recaptureLeaseAfterExpiry(session: Session) -> Bool {
        let canRecapture: Bool = session.lock.withLock {
            guard session.leaseURL != nil, !session.recaptureAttempted,
                  !session.cancelled else { return false }
            session.recaptureAttempted = true
            if let key = session.leaseKeyHash {
                leaseCaptureCache.invalidate(key)
            }
            session.leaseResolved = false
            session.degraded = false
            session.degradedReason = nil
            session.totalSize = nil
            session.captureReused = false
            return true
        }
        guard canRecapture else { return false }
        AppLogger.shared.log("PLAYER",
            "网盘复用上游已过期，失效缓存重捕获 provider=\(session.lock.withLock { session.provider.rawValue })")
        resolveLeaseIfNeeded(session: session)
        return session.lock.withLock { !session.degraded && session.leaseResolved }
    }

    /// 同步拉取一个区间（在连接处理队列调用），带字节上限防整文件载入。
    private func fetchSync(session: Session, range: ByteRangeSpec?)
        -> (status: Int, data: Data?, headers: [AnyHashable: Any]) {
        let sem = DispatchSemaphore(value: 0)
        var result: (Int, Data?, [AnyHashable: Any]) = (0, nil, [:])
        var errorCode = 0
        let cap = Int(range?.length ?? 0) + 64 * 1024
        let task = nextWorkerSession(maxWorkers: session.lock.withLock { session.currentConnections })
            .dataTask(with: upstreamRequest(session: session, range: range))
        fetchRouter.register(task: task, cap: max(cap, 64 * 1024),
                             onProgress: { [weak self, weak session] bytes in
                                 guard let self, let session else { return }
                                 self.noteUpstreamBytes(session: session, bytes: bytes)
                             }) { outcome in
            result = (outcome.status, outcome.data, outcome.headers)
            errorCode = outcome.errorCode
            if let puus = outcome.puus, !puus.isEmpty {
                session.lock.withLock { session.capturedPuus = puus }
            }
            sem.signal()
        }
        task.resume()
        if sem.wait(timeout: .now() + 30) == .timedOut {
            task.cancel()
            AppLogger.shared.log("PLAYER", "网盘上游拉取超时30s host=\(session.upstreamURL.host ?? "-")")
            return (0, nil, [:])
        }
        if result.0 == 0 {
            AppLogger.shared.log("PLAYER", "网盘上游拉取失败 errorCode=\(errorCode) host=\(session.upstreamURL.host ?? "-")")
        }
        return result
    }

    /// 上游流入记账：字节到达即记（非整片完成），浮层速率与日志
    /// 均为最近 3s 窗口平均，不再是累计平均掩盖当前卡顿。
    private func noteUpstreamBytes(session: Session, bytes: Int) {
        let now = Date()
        let uptime = ProcessInfo.processInfo.systemUptime
        let logLine: String? = session.lock.withLock {
            if session.fetchStartedAt == nil { session.fetchStartedAt = now }
            session.bytesFetched += Int64(bytes)
            session.meter.record(bytes: bytes, at: uptime)
            let last = session.lastThroughputLogAt ?? session.fetchStartedAt ?? now
            guard now.timeIntervalSince(last) >= 10,
                  let start = session.fetchStartedAt,
                  now.timeIntervalSince(start) >= 10 else { return nil }
            session.lastThroughputLogAt = now
            let mbps = session.meter.rate(at: uptime) / 1_000_000
            let conns = session.degraded ? 1 : session.currentConnections
            let reason = session.degraded
                ? " degradedReason=\(session.degradedReason ?? "unknown")" : ""
            return "网盘代理吞吐 provider=\(session.provider.rawValue) host=\(session.upstreamURL.host ?? "-") conns=\(conns) inFlight=\(session.chunkFetches.count) path=\(NetworkPathGate.shared.pathKind.rawValue)\(reason) MBps=\(String(format: "%.2f", mbps)) fetchedMiB=\(session.bytesFetched / 1024 / 1024)"
        }
        if let logLine { AppLogger.shared.log("PLAYER", logLine) }
    }

    /// 探测总长：Range bytes=0-0，看 Content-Range 的 total。
    /// 上游回 200（不支持 Range）或限流码 → 降级单连接透传。
    private func probeTotalSize(session: Session) -> Int64? {
        if let known = session.lock.withLock({ session.totalSize }) { return known }
        let (status, _, headers) = fetchSync(session: session,
                                             range: ByteRangeSpec(start: 0, end: 0))
        var total: Int64?
        // allHeaderFields 键大小写不保证，统一小写查。
        let lower = Dictionary(headers.map { (String(describing: $0.key).lowercased(), $0.value) },
                               uniquingKeysWith: { a, _ in a })
        // 206 且 Content-Range 精确对齐探针区间（0-0）才认总长；
        // 错位/畸形头不认，落入下方降级（不拿错位响应定总长）。
        if status == 206,
           let parsed = CloudContentRange.parse(
               CloudContentRange.headerValue(in: headers)),
           parsed.start == 0, parsed.end == 0 {
            total = parsed.total
        }
        if total == nil, status == 206 {
            AppLogger.shared.log("PLAYER",
                "网盘代理探测206无总长 headerKeys=\(lower.keys.sorted().joined(separator: ",")) cr=\(lower["content-range"] as? String ?? "-")")
        }
        session.lock.withLock {
            session.lastUpstreamStatus = status
            if let ct = lower["content-type"] as? String { session.contentType = ct }
            if let total, total > 0 {
                session.totalSize = total
            } else {
                session.degraded = true
                session.degradedReason = status == 206
                    ? "probe-total-no-content-range"
                    : "probe-total-status-\(status)"
                session.currentConnections = 1
            }
        }
        if total == nil {
            AppLogger.shared.log("PLAYER",
                "网盘代理探测无总长 status=\(status) provider=\(session.provider.rawValue) conns=1 reason=\(session.lock.withLock { session.degradedReason ?? "unknown" })，降级单连接透传")
        }
        return total
    }

    /// 探总长（含复用上游验活）：首探 401/403/410 判直链过期，
    /// 失效捕获缓存经 lease 重捕获一次再探；其余失败按原降级。
    private func ensureTotalSize(session: Session) -> Int64? {
        if let total = probeTotalSize(session: session) { return total }
        let status = session.lock.withLock { session.lastUpstreamStatus }
        guard LeaseProbePlan.isExpiredUpstreamStatus(status) else {
            return nil
        }
        if recaptureLeaseAfterExpiry(session: session),
           let total = probeTotalSize(session: session) {
            return total
        }
        // 重捕获失败/新直链仍过期：降级透传回 lease 本身，
        // 不透传已死直链（单连接至少能播）。
        session.lock.withLock {
            if let lease = session.leaseURL {
                session.upstreamURL = lease
                session.provider = .unknown
                session.degraded = true
                session.currentConnections = 1
                if session.degradedReason == nil {
                    session.degradedReason = "upstream-expired-status-\(status)"
                }
            }
        }
        return nil
    }

    /// 分片拉取合并令牌：取消即取消该片当前上游任务并唤醒全部
    /// 合并等待者（调度修剪/会话 teardown 用）。
    private final class ChunkFetchToken: CloudFetchToken {
        weak var proxy: CloudRangeProxy?
        weak var session: Session?
        let index: Int
        init(proxy: CloudRangeProxy, session: Session, index: Int) {
            self.proxy = proxy
            self.session = session
            self.index = index
        }
        func cancel() {
            guard let proxy, let session else { return }
            proxy.cancelChunkFetch(session: session, index: index)
        }
    }

    private func cancelChunkFetch(session: Session, index: Int) {
        let entry: Session.ChunkFetch? = session.lock.withLock {
            session.chunkFetches.removeValue(forKey: index)
        }
        guard let entry else { return }
        entry.token?.cancel()
        let completions = entry.completions
        entry.completions = []
        for completion in completions { completion(index, nil) }
    }

    private func finishChunkFetch(session: Session, entry: Session.ChunkFetch,
                                  data: Data?) {
        let isCurrent: Bool = session.lock.withLock {
            guard session.chunkFetches[entry.index] === entry else { return false }
            session.chunkFetches.removeValue(forKey: entry.index)
            return true
        }
        guard isCurrent else { return }
        let completions = entry.completions
        entry.completions = []
        for completion in completions { completion(entry.index, data) }
    }

    /// 拉取单片并入缓存，同片并发合并：serve 当前片与预取同片只拉
    /// 一份上游（旧实现各拉一份，重复字节抢连接且当前片等整片
    /// 单连接时长）。joinedByServe 标记的片不被调度修剪取消。
    /// 403/429/503 先连接数减半重试（防风控），两次降档仍失败或
    /// 不支持 Range 才降级单连接透传。
    private func fetchChunk(session: Session, chunk: CloudChunkPlanner.Chunk,
                            joinedByServe: Bool = false,
                            completion: @escaping (Int, Data?) -> Void) -> CloudFetchToken? {
        if let cached = session.cache.get(chunk.index) {
            completion(chunk.index, cached)
            return nil
        }
        let (entry, isOriginator): (Session.ChunkFetch, Bool) = session.lock.withLock {
            if let existing = session.chunkFetches[chunk.index] {
                existing.completions.append(completion)
                if joinedByServe { existing.joinedByServe = true }
                return (existing, false)
            }
            let created = Session.ChunkFetch(index: chunk.index)
            created.completions.append(completion)
            created.joinedByServe = joinedByServe
            session.chunkFetches[chunk.index] = created
            return (created, true)
        }
        guard isOriginator else { return nil }
        fetchChunkAttempt(session: session, chunk: chunk, entry: entry, attempt: 0)
        return ChunkFetchToken(proxy: self, session: session, index: chunk.index)
    }

    private func fetchChunkAttempt(session: Session, chunk: CloudChunkPlanner.Chunk,
                                   entry: Session.ChunkFetch, attempt: Int) {
        let task = nextWorkerSession(maxWorkers: session.lock.withLock { session.currentConnections })
            .dataTask(with: upstreamRequest(session: session, range: chunk.range))
        session.lock.withLock { entry.token = task }
        fetchRouter.register(task: task,
                             cap: Int(chunk.range.length) + 64 * 1024,
                             onProgress: { [weak self, weak session] bytes in
                                 guard let self, let session else { return }
                                 self.noteUpstreamBytes(session: session, bytes: bytes)
                             }) { [weak self, weak session] outcome in
            guard let self, let session else { return }
            if let puus = outcome.puus, !puus.isEmpty {
                session.lock.withLock { session.capturedPuus = puus }
            }
            // 206 + 精确长度 + Content-Range 对齐（头存在时）才入
            // 缓存：错位字节入缓存会让后续拼流整体错位。
            let rangeAligned = CloudContentRange.matches(
                header: CloudContentRange.headerValue(in: outcome.headers),
                range: chunk.range,
                totalSize: session.lock.withLock { session.totalSize })
            if outcome.status == 206, rangeAligned, let data = outcome.data,
               Int64(data.count) == chunk.range.length {
                session.cache.put(chunk.index, data: data)
                // 健康 streak 上探：限流减半后靠成功恢复连接数
                // （旧实现只降不升，maxConnections 是死代码，
                // 真机一次限流整场钉死 4 连接 ≈4MB/s）。
                let upProbed: Int? = session.lock.withLock {
                    guard !session.degraded else { return nil }
                    let cap = CloudAdaptiveConnections.cap(
                        policy: session.policy,
                        pathKind: NetworkPathGate.shared.pathKind)
                    guard let newConns = session.adaptive.recordSuccess(
                        now: ProcessInfo.processInfo.systemUptime,
                        cap: cap) else { return nil }
                    session.currentConnections = newConns
                    return newConns
                }
                if let upProbed {
                    AppLogger.shared.log("PLAYER",
                        "网盘代理连接数调整至 \(upProbed) provider=\(session.provider.rawValue) path=\(NetworkPathGate.shared.pathKind.rawValue)")
                }
                self.finishChunkFetch(session: session, entry: entry, data: data)
                return
            }
            let throttled = outcome.status == 403 || outcome.status == 429
                || outcome.status == 503
            if throttled {
                // 限流先减半重试（下限 2），不再一遇 403 整会话
                // 降级单连接；连续限流无成功达阈值（直链过期
                // 形态）才降级。退避重试防限流期连打。
                let verdict: (conns: Int, degrade: Bool) =
                    session.lock.withLock {
                        let result = session.adaptive.recordThrottle(
                            now: ProcessInfo.processInfo.systemUptime)
                        session.currentConnections = result.current
                        session.downgrades += 1
                        return (result.current, result.shouldDegrade)
                    }
                if !verdict.degrade, attempt < 4 {
                    AppLogger.shared.log("PLAYER",
                        "网盘代理限流 status=\(outcome.status) provider=\(session.provider.rawValue)，连接数降档至 \(verdict.conns) 重试 attempt=\(attempt + 1)")
                    let delay = 0.3 * Double(attempt + 1)
                    DispatchQueue.global(qos: .userInitiated)
                        .asyncAfter(deadline: .now() + delay) {
                            [weak self, weak session] in
                            guard let self, let session else { return }
                            // 等待期间被修剪取消则不再重试。
                            let stillCurrent = session.lock.withLock {
                                session.chunkFetches[chunk.index] === entry
                                    && !session.cancelled
                            }
                            guard stillCurrent else { return }
                            self.fetchChunkAttempt(
                                session: session, chunk: chunk,
                                entry: entry, attempt: attempt + 1)
                        }
                    return
                }
                if !verdict.degrade {
                    // 本片重试耗尽但会话未判死：只失败本片，
                    // 引擎重请求时再拉，不拖整会话降级。
                    self.finishChunkFetch(session: session, entry: entry,
                                          data: nil)
                    return
                }
            }
            if outcome.oversized || throttled || outcome.status == 200
                || (outcome.status == 206 && !rangeAligned) {
                let reason = outcome.oversized
                    ? "chunk-oversized-status-\(outcome.status)"
                    : (outcome.status == 206 && !rangeAligned
                        ? "chunk-content-range-mismatch"
                        : "chunk-status-\(outcome.status)")
                session.lock.withLock {
                    session.degraded = true
                    session.degradedReason = reason
                    session.currentConnections = 1
                    session.lastUpstreamStatus = outcome.status
                    // 直链过期类失败：失效捕获缓存，下次切引擎/
                    // 重进重新捕获，不再复用已死直链。
                    if LeaseProbePlan.isExpiredUpstreamStatus(outcome.status),
                       let key = session.leaseKeyHash {
                        self.leaseCaptureCache.invalidate(key)
                    }
                }
                AppLogger.shared.log("PLAYER",
                    "网盘代理分片异常 status=\(outcome.status) oversized=\(outcome.oversized) provider=\(session.provider.rawValue) conns=1 reason=\(reason)，降级单连接")
            }
            self.finishChunkFetch(session: session, entry: entry, data: nil)
        }
        task.resume()
    }

    private func fetchChunkSync(session: Session, chunk: CloudChunkPlanner.Chunk) -> Data? {
        if let cached = session.cache.get(chunk.index) { return cached }
        let sem = DispatchSemaphore(value: 0)
        var out: Data?
        _ = fetchChunk(session: session, chunk: chunk, joinedByServe: true) { _, data in
            out = data
            sem.signal()
        }
        if sem.wait(timeout: .now() + 60) == .timedOut { return nil }
        return out
    }

    /// 触发播放窗口预取：计划按在途总数限流（旧实现每片完成都再
    /// 规划 connections-1 片，在途无界堆积排队 URLSession）；
    /// 主窗口远跳（seek）修剪远离新窗口的非合并片腾连接，探针读
    /// 不调用本函数、不打穿管线。片完成后自动补位规划。
    private func schedulePrefetch(session: Session, playheadOffset: Int64,
                                  totalSize: Int64, isMain: Bool = true) {
        if session.lock.withLock({ session.cancelled }) { return }
        if isMain {
            session.lock.withLock {
                session.mainPlayheadOffset = playheadOffset
                session.mainTotalSize = totalSize
            }
        }
        let policy = session.lock.withLock { session.policy }
        let first = CloudChunkPlanner.chunkIndex(forOffset: playheadOffset, chunkBytes: policy.chunkBytes)
        let lastOffset = min(playheadOffset + policy.prefetchWindowBytes, totalSize - 1)
        let last = CloudChunkPlanner.chunkIndex(forOffset: max(lastOffset, playheadOffset),
                                                chunkBytes: policy.chunkBytes)
        let newWindow = first...max(last, first)
        let oldWindow = session.scheduler.moveWindow(to: newWindow)
        let connections = session.lock.withLock { session.currentConnections }
        if isMain, let oldWindow,
           (oldWindow.upperBound < newWindow.lowerBound
            || newWindow.upperBound < oldWindow.lowerBound) {
            // 主窗口远跳：旧窗口在途片修剪到一半连接，给新窗口腾路；
            // serve 合并等待的片保留（取消会断在服务连接）。
            let joined: Set<Int> = session.lock.withLock {
                Set(session.chunkFetches.values.filter { $0.joinedByServe }.map { $0.index })
            }
            _ = session.scheduler.trimExcess(maxInFlight: max(connections / 2, 1),
                                            keeping: joined)
        }
        let inFlightCount = session.lock.withLock { session.chunkFetches.count }
        let limit = max(connections - inFlightCount, 0)
        guard limit > 0 else { return }
        let plan = CloudChunkPlanner.plan(
            totalSize: totalSize, chunkBytes: policy.chunkBytes,
            playheadOffset: playheadOffset, windowBytes: policy.prefetchWindowBytes,
            cached: session.cache.cachedIndices,
            inFlight: session.scheduler.inFlightIndices
                .union(session.lock.withLock { Set(session.chunkFetches.keys) }),
            limit: limit)
        guard !plan.isEmpty else { return }
        session.scheduler.schedule(plan, fetch: { [weak self] chunk, done in
            guard let self else { done(chunk.index, nil); return nil }
            return self.fetchChunk(session: session, chunk: chunk, completion: done)
        }, onChunk: { [weak self, weak session] _, _ in
            // 片完成腾出连接：按主窗口补位规划，保持管线满载。
            guard let self, let session else { return }
            let (mainOffset, mainTotal) = session.lock.withLock {
                (session.mainPlayheadOffset, session.mainTotalSize)
            }
            if let mainOffset, let mainTotal {
                self.schedulePrefetch(session: session, playheadOffset: mainOffset,
                                      totalSize: mainTotal, isMain: false)
            }
        })
    }

    // MARK: 响应服务

    private func serve(session: Session, rangeHeader: String?, headOnly: Bool, on connection: NWConnection) {
        session.lock.withLock {
            session.activeServeCount += 1
            session.lastServedAt = Date()
        }
        defer {
            session.lock.withLock {
                session.activeServeCount = max(session.activeServeCount - 1, 0)
                session.lastServedAt = Date()
            }
        }
        resolveLeaseIfNeeded(session: session)
        let degraded = session.lock.withLock { session.degraded }
        guard !degraded, let total = ensureTotalSize(session: session) else {
            serveDegraded(session: session, rangeHeader: rangeHeader, headOnly: headOnly, on: connection)
            return
        }
        let range = ByteRangeSpec.parse(header: rangeHeader, totalSize: total)
            ?? ByteRangeSpec(start: 0, end: total - 1)
        let isPartial = rangeHeader != nil
        // 探针读（mkv Cues/moov 尾探等小 Range 远离主窗口）：精确
        // 子区间直取，不等整片 2MiB 单连接、不抢主预取窗口。
        // HEAD 只回头不触发预取（引擎 GET 随后自会建主窗口）。
        let mainOffset = session.lock.withLock { session.mainPlayheadOffset }
        if !headOnly,
           CloudProbePolicy.isProbe(range: range, hasRangeHeader: isPartial,
                                    mainPlayheadOffset: mainOffset) {
            serveProbe(session: session, range: range, total: total, on: connection)
            return
        }
        if !headOnly {
            schedulePrefetch(session: session, playheadOffset: range.start, totalSize: total)
        }

        let contentType = session.lock.withLock { session.contentType }
        var head = "HTTP/1.1 \(isPartial ? 206 : 200) \(isPartial ? "Partial Content" : "OK")\r\n"
        head += "Content-Type: \(contentType)\r\n"
        head += "Content-Length: \(range.length)\r\n"
        head += "Accept-Ranges: bytes\r\n"
        if isPartial {
            head += "Content-Range: \(range.contentRangeHeader(totalSize: total))\r\n"
        }
        head += "Connection: close\r\n\r\n"
        guard sendAll(on: connection, data: Data(head.utf8)) else { return }
        if headOnly { connection.cancel(); return }

        // 按片顺序拼流：当前片同步等（或命中缓存），后续片已被预取并行填充。
        var offset = range.start
        for idx in CloudChunkPlanner.chunksCovering(range, chunkBytes: session.policy.chunkBytes) {
            if session.lock.withLock({ session.cancelled }) { connection.cancel(); return }
            guard let chunkRange = CloudChunkPlanner.chunkRange(
                index: idx, chunkBytes: session.policy.chunkBytes, totalSize: total) else { break }
            let chunk = CloudChunkPlanner.Chunk(index: idx, range: chunkRange)
            guard let data = fetchChunkSync(session: session, chunk: chunk) else {
                // 中途失败：已发响应头无法改状态，断开让播放器重试/换线；
                // 若已降级，后续请求走单连接透传。
                connection.cancel()
                return
            }
            let sliceStart = Int(max(offset - chunkRange.start, 0))
            let sliceEnd = Int(min(range.end - chunkRange.start + 1, Int64(data.count)))
            guard sliceStart < sliceEnd else { continue }
            let slice = data.subdata(in: sliceStart..<sliceEnd)
            if !sendAll(on: connection, data: slice) { return }
            offset += Int64(slice.count)
            // 播放点推进后滚动预取窗口。
            schedulePrefetch(session: session, playheadOffset: offset, totalSize: total)
        }
        connection.cancel()
    }

    /// 探针快路：精确子区间上游直取（小字节单连接也快），同时后台
    /// 拉含该区间的整片入缓存供后续顺序读；不移动主预取窗口。
    private func serveProbe(session: Session, range: ByteRangeSpec,
                            total: Int64, on connection: NWConnection) {
        let policy = session.lock.withLock { session.policy }
        if let chunkRange = CloudChunkPlanner.chunkRange(
            index: CloudChunkPlanner.chunkIndex(forOffset: range.start,
                                                chunkBytes: policy.chunkBytes),
            chunkBytes: policy.chunkBytes, totalSize: total),
           !session.cache.contains(CloudChunkPlanner.chunkIndex(
               forOffset: range.start, chunkBytes: policy.chunkBytes)) {
            let chunk = CloudChunkPlanner.Chunk(
                index: CloudChunkPlanner.chunkIndex(forOffset: range.start,
                                                    chunkBytes: policy.chunkBytes),
                range: chunkRange)
            _ = fetchChunk(session: session, chunk: chunk) { _, _ in }
        }
        // 含探针区间的片已缓存时直接切缓存，零上游请求。
        let idx = CloudChunkPlanner.chunkIndex(forOffset: range.start,
                                               chunkBytes: policy.chunkBytes)
        if let cached = session.cache.get(idx),
           let chunkRange = CloudChunkPlanner.chunkRange(
               index: idx, chunkBytes: policy.chunkBytes, totalSize: total),
           range.end <= chunkRange.end {
            let sliceStart = Int(range.start - chunkRange.start)
            let sliceEnd = Int(range.end - chunkRange.start + 1)
            if sliceStart >= 0, sliceEnd <= cached.count, sliceStart < sliceEnd {
                let contentType = session.lock.withLock { session.contentType }
                var head = "HTTP/1.1 206 Partial Content\r\n"
                head += "Content-Type: \(contentType)\r\n"
                head += "Content-Length: \(range.length)\r\n"
                head += "Accept-Ranges: bytes\r\n"
                head += "Content-Range: \(range.contentRangeHeader(totalSize: total))\r\n"
                head += "Connection: close\r\n\r\n"
                guard sendAll(on: connection, data: Data(head.utf8)) else { return }
                _ = sendAll(on: connection, data: cached.subdata(in: sliceStart..<sliceEnd))
                connection.cancel()
                return
            }
        }
        let (status, data, headers) = fetchSync(session: session, range: range)
        guard status == 206, let data, Int64(data.count) == range.length,
              CloudContentRange.matches(
                  header: CloudContentRange.headerValue(in: headers),
                  range: range, totalSize: total) else {
            // 探针直取失败/错位：回退分片路径（合并等待整片）保语义。
            serveChunkRange(session: session, range: range, total: total, on: connection)
            return
        }
        let contentType = session.lock.withLock { session.contentType }
        var head = "HTTP/1.1 206 Partial Content\r\n"
        head += "Content-Type: \(contentType)\r\n"
        head += "Content-Length: \(range.length)\r\n"
        head += "Accept-Ranges: bytes\r\n"
        head += "Content-Range: \(range.contentRangeHeader(totalSize: total))\r\n"
        head += "Connection: close\r\n\r\n"
        guard sendAll(on: connection, data: Data(head.utf8)) else { return }
        _ = sendAll(on: connection, data: data)
        connection.cancel()
    }

    /// 分片拼流服务一个区间（探针回退用；主路径在 serve 内联滚动预取）。
    private func serveChunkRange(session: Session, range: ByteRangeSpec,
                                 total: Int64, on connection: NWConnection) {
        let policy = session.lock.withLock { session.policy }
        let contentType = session.lock.withLock { session.contentType }
        var head = "HTTP/1.1 206 Partial Content\r\n"
        head += "Content-Type: \(contentType)\r\n"
        head += "Content-Length: \(range.length)\r\n"
        head += "Accept-Ranges: bytes\r\n"
        head += "Content-Range: \(range.contentRangeHeader(totalSize: total))\r\n"
        head += "Connection: close\r\n\r\n"
        guard sendAll(on: connection, data: Data(head.utf8)) else { return }
        var offset = range.start
        for idx in CloudChunkPlanner.chunksCovering(range, chunkBytes: policy.chunkBytes) {
            guard let chunkRange = CloudChunkPlanner.chunkRange(
                index: idx, chunkBytes: policy.chunkBytes, totalSize: total) else { break }
            let chunk = CloudChunkPlanner.Chunk(index: idx, range: chunkRange)
            guard let data = fetchChunkSync(session: session, chunk: chunk) else {
                connection.cancel()
                return
            }
            let sliceStart = Int(max(offset - chunkRange.start, 0))
            let sliceEnd = Int(min(range.end - chunkRange.start + 1, Int64(data.count)))
            guard sliceStart < sliceEnd else { continue }
            if !sendAll(on: connection, data: data.subdata(in: sliceStart..<sliceEnd)) { return }
            offset += Int64(sliceEnd - sliceStart)
        }
        connection.cancel()
    }

    /// 降级：单连接顺序透传（4MiB 切片拉取，保请求头，内存有界）。
    /// 每会话只打一行降级日志：provider/conns=1/reason 如实标注，
    /// 不再出现降级单连接却日志 conns=16 的误标。
    private func serveDegraded(session: Session, rangeHeader: String?, headOnly: Bool, on connection: NWConnection) {
        let shouldLog: Bool = session.lock.withLock {
            if session.degradedLogged { return false }
            session.degradedLogged = true
            session.currentConnections = 1
            return true
        }
        if shouldLog {
            let (provider, reason) = session.lock.withLock {
                (session.provider.rawValue, session.degradedReason ?? "unknown")
            }
            AppLogger.shared.log("PLAYER",
                "网盘代理降级单连接透传 provider=\(provider) conns=1 reason=\(reason)")
        }
        let total = session.lock.withLock { session.totalSize }
        let range = ByteRangeSpec.parse(header: rangeHeader, totalSize: total)
        // 无总长且无 Range：整文件透传，Content-Length 未知用 close 定界。
        let sliceBytes: Int64 = 4 * 1024 * 1024
        var offset = range?.start ?? 0
        let end = range?.end
        var headSent = false

        while true {
            if session.lock.withLock({ session.cancelled }) { connection.cancel(); return }
            let sliceEnd = end.map { min(offset + sliceBytes - 1, $0) } ?? (offset + sliceBytes - 1)
            let slice = ByteRangeSpec(start: offset, end: sliceEnd)
            let (status, data, headers) = fetchSync(session: session, range: slice)
            guard (status == 206 || status == 200), let data, !data.isEmpty else {
                if !headSent { sendSimple(on: connection, status: status == 0 ? 502 : status) }
                else { connection.cancel() }
                return
            }
            // 206 带 Content-Range 时必须与本切片对齐（起点=offset、
            // 长度=data 长度、终点不越切片），错位字节绝不拼给播放器。
            if status == 206,
               let crHeader = CloudContentRange.headerValue(in: headers),
               !crHeader.trimmingCharacters(in: .whitespaces).isEmpty {
                let parsed = CloudContentRange.parse(crHeader)
                guard let parsed, parsed.start == slice.start,
                      parsed.end <= slice.end,
                      parsed.end - parsed.start + 1 == Int64(data.count) else {
                    if !headSent { sendSimple(on: connection, status: 502) }
                    else { connection.cancel() }
                    return
                }
            }
            if !headSent {
                let contentType = (headers["Content-Type"] as? String) ?? "application/octet-stream"
                var head = "HTTP/1.1 \(range != nil ? 206 : 200) \(range != nil ? "Partial Content" : "OK")\r\n"
                head += "Content-Type: \(contentType)\r\n"
                head += "Accept-Ranges: bytes\r\n"
                if let range, let total {
                    head += "Content-Length: \(range.length)\r\n"
                    head += "Content-Range: \(range.contentRangeHeader(totalSize: total))\r\n"
                }
                head += "Connection: close\r\n\r\n"
                guard sendAll(on: connection, data: Data(head.utf8)) else { return }
                headSent = true
                if headOnly { connection.cancel(); return }
            }
            // 上游忽略 Range 回整文件时只取所需切片，避免把整文件塞给播放器错位。
            let usable: Data
            if status == 200, range != nil, Int64(data.count) > slice.length {
                usable = data.prefix(Int(slice.length))
            } else {
                usable = data
            }
            if !sendAll(on: connection, data: usable) { return }
            // 流入已由 fetchSync 进度回调计量，不重复记账。
            offset += Int64(usable.count)
            if let end, offset > end { break }
            if Int64(data.count) < slice.length { break } // EOF
            if status == 200, range == nil { break } // 整文件已一次返回
        }
        connection.cancel()
    }

    private func sendSimple(on connection: NWConnection, status: Int) {
        let head = "HTTP/1.1 \(status) Error\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
        _ = sendAll(on: connection, data: Data(head.utf8))
        connection.cancel()
    }

    /// 同步发送（连接处理队列调用），失败返回 false。
    private func sendAll(on connection: NWConnection, data: Data) -> Bool {
        let sem = DispatchSemaphore(value: 0)
        var ok = false
        connection.send(content: data, completion: .contentProcessed { error in
            ok = error == nil
            sem.signal()
        })
        if sem.wait(timeout: .now() + 30) == .timedOut {
            connection.cancel()
            return false
        }
        return ok
    }
}

// MARK: - 双引擎统一入口

/// 播放代理协调：网盘多连接优先，HLS 预拉其次，互斥。
/// 关闭 cloudAccelEnabled 时网盘 0 介入（lease/直链走旧路径）。
enum PlaybackProxy {
    struct Prepared {
        var urlString: String
        var sessionId: String?
        var isCloud: Bool
    }

    static func prepare(for result: PlayResult, startAt: Double) -> Prepared {
        // 302 交棒已注册的回环云盘 URL：克隆会话归本引擎所有
        // （stop/load 时 cancel），cloud 标记与速率口径随之生效；
        // 旧实现原样透传且 sessionId=nil，mpv 大 demuxer/
        // AV 前向缓冲与网盘速率全不触发，会话也无人回收。
        if let existingSid = CloudRangeProxy.cloudSessionId(fromLoopbackURL: result.url),
           let cloned = CloudRangeProxy.shared.cloneSession(existingSid) {
            return Prepared(urlString: cloned.urlString,
                            sessionId: cloned.sessionId, isCloud: true)
        }
        if AppStore.shared.settings.cloudAccelEnabled {
            let cloud = CloudRangeProxy.shared.preparePlaybackURL(for: result)
            if let sid = cloud.sessionId {
                return Prepared(urlString: cloud.urlString, sessionId: sid, isCloud: true)
            }
        }
        let hls = HLSPrefetchProxy.shared.preparePlaybackURL(for: result, startAt: startAt)
        return Prepared(urlString: hls.urlString, sessionId: hls.sessionId, isCloud: false)
    }

    static func cancel(_ sessionId: String?) {
        CloudRangeProxy.shared.cancelSession(sessionId)
        HLSPrefetchProxy.shared.cancelSession(sessionId)
    }

    /// 云盘会话上游流入速率（字节/秒）；非云盘/无流入返回 nil。
    static func cloudThroughput(sessionId: String?) -> Double? {
        CloudRangeProxy.shared.throughput(sessionId: sessionId)
    }

    /// 浮层速率口径统一（纯逻辑）：代理流入优先并标注「网盘加速」，
    /// 无代理流入回退引擎读速标注「引擎缓冲」——旧实现 AV 显示
    /// accessLog、mpv 不显示，双引擎不可比。
    static func resolveSpeed(proxyRate: Double?,
                             engineRate: Double) -> (rate: Double, label: String) {
        if let proxyRate, proxyRate > 0 {
            return (proxyRate, "网盘加速")
        }
        return (max(engineRate, 0), engineRate > 0 ? "引擎缓冲" : "")
    }
}

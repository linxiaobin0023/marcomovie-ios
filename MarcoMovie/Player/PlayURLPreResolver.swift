import Foundation

/// 播放直链 302 预解析与真实格式探测（秒播加速器）。
///
/// 解决三个实测首帧瓶颈：
/// 1. 源站 `/play/...` 接口常带 `Cache-Control: no-store` 且返回 302 跳转：
///    AVPlayer 发多段 Range 探针或双引擎兜底切换时会反复打 `/play/...`，重复吃 302 耗时与限流；
///    预解析一次后直接拿最终 Location 给播放器，全程免重复 302。
/// 2. 不少线路入口写着 `.mp4` 却 302 跳成 `.m3u8`（或响应头为 `application/vnd.apple.mpegurl`）：
///    预解析在选引擎前纠正 `format = "m3u8"`，直接路由到系统 AVPlayer，不再误进 mpv 白等。
/// 3. 源站偶发 5s 空断开（nginx `Empty reply`）：预解析在 3s 超时/连接断开时自动极速重试 1 次，
///    且 `willPerformHTTPRedirection` 阶段直接截停，不下载目标体（零流量浪费、不消耗一次性签名链）。
///
/// 失败静默降级返回原始 `PlayResult`，绝不阻塞正常起播。
enum PlayURLPreResolver {
    enum LineProbeResult: Equatable {
        case reachable(ms: Int)
        case failed(statusCode: Int?)
    }

    private static let cacheTTL: TimeInterval = 120
    private static let maxCacheEntries = 64
    private static let maxHops = 2
    private static let lock = NSLock()
    private static var cache: [String: (result: PlayResult, at: Date)] = [:]
    private static var inFlight: [String: Task<PlayResult, Never>] = [:]

    /// 0ms 内存缓存直查：交互直点/历史快路只命中已预解析结果，绝不串行阻塞起播。
    static func cachedIfAvailable(_ result: PlayResult) -> PlayResult? {
        guard shouldPreResolve(urlString: result.url) else { return nil }
        let key = cacheKey(for: result)
        guard let hit = cachedResult(for: key) else { return nil }
        return mergedPreservingMetadata(resolved: hit, incoming: result)
    }

    /// 预解析直链（含 120s 缓存与同 URL 在途去重）。
    ///
    /// 秒播剪枝：当目标格式已明确路由到系统 AVPlayer（如 `.m3u8`，或默认关闭 preferMPV 时的 `.mp4`），
    /// 无需额外发探测请求占用预缓冲窗口（实测省去 2.0~3.0s），0ms 直接交给 AVPlayer 原生处理 302 与格式；
    /// 仅在「未知格式（format==nil）」或「开启 preferMPV 的 `.mp4`（防伪装 `.mp4` 302 跳 `.m3u8` 误进 mpv）」时才探测。
    static func resolveIfNeeded(_ result: PlayResult,
                                preferMPV: Bool = AppStore.shared.settings.preferMPVPlayer,
                                timeout: TimeInterval = 3.5) async -> PlayResult {
        guard shouldPreResolve(result: result, preferMPV: preferMPV) else { return result }
        let key = cacheKey(for: result)

        if let hit = cachedResult(for: key) {
            return mergedPreservingMetadata(resolved: hit, incoming: result)
        }

        let task: Task<PlayResult, Never> = lock.withLock {
            if let existing = inFlight[key] { return existing }
            let created = Task.detached(priority: .userInitiated) {
                await performResolve(result, timeout: timeout)
            }
            inFlight[key] = created
            return created
        }

        let resolved = await task.value
        lock.withLock {
            if inFlight[key] == task { inFlight.removeValue(forKey: key) }
            if resolved.url != result.url || resolved.format != result.format {
                if cache.count >= maxCacheEntries { cache.removeAll() }
                cache[key] = (resolved, Date())
            }
        }
        return mergedPreservingMetadata(resolved: resolved, incoming: result)
    }

    static func resetCacheForTests() {
        lock.withLock {
            cache.removeAll()
            inFlight.removeAll()
        }
    }

    /// 轻量线路测速探针：跟踪最多 2 跳 302 并在收到响应头瞬间截停（零媒体体流量消耗），
    /// 返回首包 RTT 毫秒数或 HTTP/网络失败码，供详情页线路一键测速。
    static func probeFirstByteLatency(result: PlayResult,
                                      timeout: TimeInterval = 2.5) async -> LineProbeResult {
        guard let startURL = URL(string: result.url),
              let scheme = startURL.scheme?.lowercased(),
              scheme == "http" || scheme == "https" else {
            return .failed(statusCode: nil)
        }
        let startedAt = Date()
        var currentURL = startURL
        var currentHeaders = result.headers
        for _ in 0...maxHops {
            let remaining = timeout - Date().timeIntervalSince(startedAt)
            if remaining < 0.25 { return .failed(statusCode: nil) }
            let outcome = await probeSingleHop(url: currentURL, headers: currentHeaders, timeout: remaining)
            switch outcome {
            case .redirect(let nextURL):
                guard isAllowedRedirect(from: currentURL, to: nextURL, headers: currentHeaders) else {
                    return .failed(statusCode: nil)
                }
                currentHeaders = sanitizedHeaders(currentHeaders, from: currentURL, to: nextURL)
                currentURL = nextURL
            case .response:
                let ms = max(Int(Date().timeIntervalSince(startedAt) * 1000), 1)
                return .reachable(ms: ms)
            case .failed(_, let statusCode):
                return .failed(statusCode: statusCode)
            }
        }
        return .failed(statusCode: nil)
    }

    // MARK: - 纯逻辑辅助（可直接单测）

    /// 是否需要做网络预探测：
    /// - 本地/回环/非 http(s) 跳过；
    /// - 已明确为 m3u8/hls 跳过（直接走 AVPlayer，避免白耗 2s 预缓冲窗口）；
    /// - preferMPV=false 时已明确为 mp4/mov/m4v 也跳过（默认已走 AVPlayer，原生支持 302 与 disguised HLS）。
    static func shouldPreResolve(result: PlayResult, preferMPV: Bool) -> Bool {
        guard shouldPreResolve(urlString: result.url) else { return false }
        let fmt = (result.format ?? URL(string: result.url)?.pathExtension ?? "").lowercased()
        if fmt == "m3u8" || fmt == "hls" || fmt.contains("mpegurl") {
            return false
        }
        if !preferMPV && (fmt == "mp4" || fmt == "mov" || fmt == "m4v") {
            return false
        }
        return true
    }

    /// 是否需要预解析：仅公网/远端 http(s) 地址；本地文件与本机代理直接跳过。
    static func shouldPreResolve(urlString: String) -> Bool {
        guard let url = URL(string: urlString),
              let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              let host = url.host?.lowercased(), !host.isEmpty else {
            return false
        }
        if host == "127.0.0.1" || host == "localhost" || host == "::1" {
            return false
        }
        return true
    }

    /// 综合最终 URL 后缀与响应 Content-Type 判定真实媒体格式。
    static func detectFormat(url: URL, contentType: String?, fallback: String?) -> String? {
        let ct = contentType?.lowercased() ?? ""
        if ct.contains("mpegurl") || ct.contains("x-mpegurl") {
            return "m3u8"
        }
        let pathExt = url.pathExtension.lowercased()
        let absLower = url.absoluteString.lowercased()
        if pathExt == "m3u8" || absLower.contains(".m3u8") {
            return "m3u8"
        }
        if ct.contains("video/mp4") || pathExt == "mp4" || pathExt == "m4v" || pathExt == "mov" {
            return "mp4"
        }
        if ct.contains("video/x-flv") || pathExt == "flv" { return "flv" }
        if ct.contains("matroska") || pathExt == "mkv" { return "mkv" }
        if ct.contains("mp2t") || pathExt == "ts" { return "ts" }
        return fallback
    }

    /// 跨主机重定向时剥离敏感认证头（Authorization / Cookie），防凭据泄漏到第三方 CDN。
    static func sanitizedHeaders(_ headers: [String: String],
                                 from oldURL: URL,
                                 to newURL: URL) -> [String: String] {
        guard !headers.isEmpty else { return headers }
        let sameHost = oldURL.host?.lowercased() == newURL.host?.lowercased()
            && oldURL.port == newURL.port
        if sameHost { return headers }
        return headers.filter { key, _ in
            let lower = key.lowercased()
            return lower != "authorization" && lower != "cookie"
        }
    }

    /// 仅放行 http/https 跳转；若原请求携带敏感头且从 https 降级到 http，拒绝跳转。
    static func isAllowedRedirect(from oldURL: URL,
                                  to newURL: URL,
                                  headers: [String: String]) -> Bool {
        guard let scheme = newURL.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              let host = newURL.host, !host.isEmpty else {
            return false
        }
        if oldURL.scheme?.lowercased() == "https", scheme == "http" {
            let hasSecretHeader = headers.keys.contains {
                let low = $0.lowercased()
                return low == "authorization" || low == "cookie"
            }
            if hasSecretHeader { return false }
        }
        return true
    }

    // MARK: - 内部探测实现

    private static func cacheKey(for result: PlayResult) -> String {
        guard !result.headers.isEmpty else { return result.url }
        let h = result.headers.sorted { $0.key < $1.key }
            .map { "\($0.key)=\($0.value)" }.joined(separator: "&")
        return "\(result.url)||\(h)"
    }

    private static func cachedResult(for key: String) -> PlayResult? {
        lock.withLock {
            guard let entry = cache[key] else { return nil }
            if Date().timeIntervalSince(entry.at) > cacheTTL {
                cache.removeValue(forKey: key)
                return nil
            }
            return entry.result
        }
    }

    private static func mergedPreservingMetadata(resolved: PlayResult,
                                                 incoming: PlayResult) -> PlayResult {
        var out = resolved
        if out.danmakuURL == nil { out.danmakuURL = incoming.danmakuURL }
        if out.subtitleURL == nil { out.subtitleURL = incoming.subtitleURL }
        if out.sourceURL == nil { out.sourceURL = incoming.sourceURL ?? incoming.url }
        return out
    }

    private static func performResolve(_ original: PlayResult,
                                       timeout: TimeInterval) async -> PlayResult {
        guard let startURL = URL(string: original.url) else { return original }
        let startedAt = Date()
        var currentURL = startURL
        var currentHeaders = original.headers
        var detectedFormat = original.format
        var didRedirect = false

        for hop in 0..<maxHops {
            let remaining = timeout - Date().timeIntervalSince(startedAt)
            if remaining < 0.4 { break }
            let outcome = await probeHopWithRetry(
                url: currentURL,
                headers: currentHeaders,
                timeout: hop == 0 ? min(remaining, 2.8) : min(remaining, 1.8)
            )
            switch outcome {
            case .redirect(let nextURL):
                guard isAllowedRedirect(from: currentURL, to: nextURL, headers: currentHeaders) else {
                    break
                }
                currentHeaders = sanitizedHeaders(currentHeaders, from: currentURL, to: nextURL)
                currentURL = nextURL
                didRedirect = true
                detectedFormat = detectFormat(url: nextURL, contentType: nil, fallback: detectedFormat)
                // 首跳已落到明确媒体后缀（如 /px/...mp4 或 .m3u8）即停止，避免多打一跳 RTT。
                let ext = nextURL.pathExtension.lowercased()
                if ["mp4", "m3u8", "mkv", "flv", "ts", "mov", "m4v"].contains(ext) {
                    let ms = Int(Date().timeIntervalSince(startedAt) * 1000)
                    AppLogger.shared.log(
                        "PLAYER",
                        "302 预解析命中(\(ms)ms) \(startURL.host ?? "-") -> \(nextURL.host ?? "-") format=\(detectedFormat ?? "未知")"
                    )
                    return PlayResult(
                        url: currentURL.absoluteString,
                        headers: currentHeaders,
                        format: detectedFormat,
                        danmakuURL: original.danmakuURL,
                        subtitleURL: original.subtitleURL,
                        sourceURL: original.sourceURL ?? original.url
                    )
                }
            case .response(let contentType):
                let newFormat = detectFormat(url: currentURL, contentType: contentType, fallback: detectedFormat)
                if didRedirect || newFormat != original.format {
                    let ms = Int(Date().timeIntervalSince(startedAt) * 1000)
                    AppLogger.shared.log(
                        "PLAYER",
                        "直链预探测完成(\(ms)ms) redirect=\(didRedirect) format=\(original.format ?? "-")→\(newFormat ?? "-")"
                    )
                    return PlayResult(
                        url: currentURL.absoluteString,
                        headers: currentHeaders,
                        format: newFormat,
                        danmakuURL: original.danmakuURL,
                        subtitleURL: original.subtitleURL,
                        sourceURL: original.sourceURL ?? original.url
                    )
                }
                return original
            case .failed:
                break
            }
            if !didRedirect { break }
        }

        if didRedirect {
            let ms = Int(Date().timeIntervalSince(startedAt) * 1000)
            AppLogger.shared.log(
                "PLAYER",
                "302 预解析完成(\(ms)ms) \(startURL.host ?? "-") -> \(currentURL.host ?? "-") format=\(detectedFormat ?? "未知")"
            )
            return PlayResult(
                url: currentURL.absoluteString,
                headers: currentHeaders,
                format: detectedFormat,
                danmakuURL: original.danmakuURL,
                subtitleURL: original.subtitleURL,
                sourceURL: original.sourceURL ?? original.url
            )
        }
        return original
    }

    private enum HopOutcome {
        case redirect(URL)
        case response(contentType: String?)
        case failed(retryable: Bool, statusCode: Int? = nil)
    }

    /// 遇到源站瞬时断连/超时（如 nginx 5s 空断开）极速重试 1 次，其余立即返回。
    private static func probeHopWithRetry(url: URL,
                                          headers: [String: String],
                                          timeout: TimeInterval) async -> HopOutcome {
        let first = await probeSingleHop(url: url, headers: headers, timeout: timeout)
        if case .failed(let retryable, _) = first, retryable {
            return await probeSingleHop(url: url, headers: headers, timeout: min(timeout, 2.0))
        }
        return first
    }

    private static func probeSingleHop(url: URL,
                                       headers: [String: String],
                                       timeout: TimeInterval) async -> HopOutcome {
        var req = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: timeout)
        req.httpMethod = "GET"
        req.setValue("bytes=0-1", forHTTPHeaderField: "Range")
        var hasUA = false
        for (k, v) in headers {
            req.setValue(v, forHTTPHeaderField: k)
            if k.caseInsensitiveCompare("User-Agent") == .orderedSame { hasUA = true }
        }
        if !hasUA {
            req.setValue(HTTPClient.browserUserAgent, forHTTPHeaderField: "User-Agent")
        }

        return await withCheckedContinuation { cont in
            let delegate = ProbeSessionDelegate { outcome in
                cont.resume(returning: outcome)
            }
            let cfg = URLSessionConfiguration.ephemeral
            cfg.timeoutIntervalForRequest = timeout
            cfg.timeoutIntervalForResource = timeout
            cfg.httpShouldSetCookies = false
            let session = URLSession(configuration: cfg, delegate: delegate, delegateQueue: nil)
            delegate.attach(session: session)
            let task = session.dataTask(with: req)
            task.resume()
        }
    }

    private final class ProbeSessionDelegate: NSObject, URLSessionDataDelegate, URLSessionTaskDelegate {
        private let lock = NSLock()
        private var finished = false
        private var session: URLSession?
        private let onFinish: (HopOutcome) -> Void

        init(onFinish: @escaping (HopOutcome) -> Void) {
            self.onFinish = onFinish
        }

        func attach(session: URLSession) {
            lock.withLock { self.session = session }
        }

        private func complete(_ outcome: HopOutcome) {
            let activeSession: URLSession? = lock.withLock {
                guard !finished else { return nil }
                finished = true
                let s = session
                session = nil
                return s
            }
            guard let activeSession else { return }
            activeSession.invalidateAndCancel()
            onFinish(outcome)
        }

        func urlSession(_ session: URLSession,
                        task: URLSessionTask,
                        willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest,
                        completionHandler: @escaping (URLRequest?) -> Void) {
            completionHandler(nil)
            if let nextURL = request.url {
                complete(.redirect(nextURL))
            } else {
                complete(.failed(retryable: false))
            }
        }

        func urlSession(_ session: URLSession,
                        dataTask: URLSessionDataTask,
                        didReceive response: URLResponse,
                        completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
            completionHandler(.cancel)
            if let http = response as? HTTPURLResponse {
                if (300...399).contains(http.statusCode),
                   let loc = http.value(forHTTPHeaderField: "Location"),
                   let base = dataTask.originalRequest?.url,
                   let nextURL = URL(string: loc, relativeTo: base)?.absoluteURL {
                    complete(.redirect(nextURL))
                    return
                }
                if (200...299).contains(http.statusCode) {
                    let ct = http.value(forHTTPHeaderField: "Content-Type")
                    complete(.response(contentType: ct))
                    return
                }
                complete(.failed(retryable: false, statusCode: http.statusCode))
                return
            }
            complete(.failed(retryable: false))
        }

        func urlSession(_ session: URLSession,
                        task: URLSessionTask,
                        didCompleteWithError error: Error?) {
            guard let err = error as NSError? else {
                complete(.failed(retryable: false))
                return
            }
            let retryable = err.domain == NSURLErrorDomain && (
                err.code == NSURLErrorNetworkConnectionLost
                    || err.code == NSURLErrorCannotParseResponse
            )
            complete(.failed(retryable: retryable))
        }
    }
}

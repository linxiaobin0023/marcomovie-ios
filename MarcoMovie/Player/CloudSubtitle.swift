import Foundation

// MARK: - 网盘同目录外挂字幕（发现 / 排序 / 下载 / 解析）
//
// 根因（2026-12-27 真机反馈「字幕无法加载网盘中字幕」）：
// 全链路此前根本没有同目录字幕发现——
// (1) 自有网盘浏览（CloudBrowseView）只把视频 PlayResult 交给
//     PlayerView，同目录文件列表在浏览页手里却从未筛字幕；
// (2) 源侧网盘线（spider playerContent）按 TVBox 惯例在
//     `subt` 字段回同目录字幕地址，CSP/JS 解析层只透传
//     danmaku，subt 被直接丢弃（见 PlayResult.subtitleURL）。
// 播放器侧其实已有引擎无关的外挂字幕渲染（SubtitleOverlay
// 按 timeline 出字，AV/mpv 双引擎共用），缺的只是
// 「发现 → 下载 → 解析 → 喂 cues」这一段，本文件补齐。
// 无同目录字幕时明示（toast），不静默装没事。

/// 同目录字幕候选排序（纯逻辑，mock 文件列表单测覆盖）。
enum CloudSubtitleMatcher {
    /// 可解析字幕扩展名（与 SubtitleParser 能力一致；
    /// .sub/.idx 等解析不了的不冒充候选）。
    static let subtitleExtensions: Set<String> = ["srt", "ass", "ssa", "vtt", "smi", "sami"]
    /// 字幕文件大小上限：超此基本不是字幕（误命名视频等）。
    static let maxSubtitleBytes: Int64 = 20 * 1024 * 1024

    /// 语言后缀偏好（分值越高越优先）：简中 > 繁中 > 中英双语
    /// > 英文 > 其他。匹配 stem 后缀 token（.chs / -zh-Hans /
    /// _简体 等形态）。
    private static let languageBonus: [(tokens: [String], bonus: Int)] = [
        (["chs", "zh-hans", "zh_cn", "zh-cn", "sc", "简体", "简中", "chs&eng", "中英"], 8),
        (["cht", "zh-hant", "zh_tw", "zh-tw", "tc", "繁体", "繁中"], 6),
        (["zh", "chi", "zho", "中文", "中字"], 5),
        (["eng", "en", "英文"], 2),
    ]

    /// 从同目录文件列表里为视频挑字幕候选（按匹配度降序）。
    /// 规则（保守防串集）：
    /// - 同名 stem（归一后相等）最优先，其次 stem+语言后缀；
    /// - 集号（S01E02/E02/EP02/第2集）双方都有时必须一致，
    ///   不一致直接排除（宁可无字幕不可串集）；
    /// - 集号一致且标题前缀共享（如 Show.S01E02.1080p.mkv 与
    ///   Show.S01E02.chs.srt）次优先；
    /// - 全目录只有一个字幕文件时兜底采用（movie.mkv +
    ///   subtitle.srt 的常见形态），多字幕无匹配则不猜。
    static func candidates(videoName: String,
                           siblings: [CloudItem]) -> [CloudItem] {
        let videoStem = stem(of: videoName)
        let videoNorm = normalize(videoStem)
        let videoEpisode = episodeToken(in: videoStem)
        let subtitles = siblings.filter { item in
            guard !item.isFolder else { return false }
            let ext = (item.name as NSString).pathExtension.lowercased()
            guard subtitleExtensions.contains(ext) else { return false }
            if let size = item.size, size > maxSubtitleBytes { return false }
            return true
        }
        guard !subtitles.isEmpty else { return [] }

        var scored: [(item: CloudItem, score: Int)] = []
        for item in subtitles {
            let subStem = stem(of: item.name)
            let subNorm = normalize(subStem)
            let subEpisode = episodeToken(in: subStem)
            // 集号双方明确且不一致 = 别集字幕，排除。
            if let videoEpisode, let subEpisode,
               videoEpisode != subEpisode {
                continue
            }
            var score: Int? = nil
            if subNorm == videoNorm {
                score = 100
            } else if let suffix = languageSuffix(subStem: subStem,
                                                  videoStem: videoStem) {
                score = 90 + suffix
            } else if let videoEpisode, subEpisode == videoEpisode,
                      sharesTitlePrefix(videoStem: videoStem,
                                        subStem: subStem) {
                score = 70 + languageBonus(in: subStem)
            }
            if let score {
                scored.append((item, score))
            }
        }
        if scored.isEmpty, subtitles.count == 1 {
            // 唯一字幕兜底（集号明确不一致时不采用，防串集）。
            let only = subtitles[0]
            if let subEp = episodeToken(in: stem(of: only.name)),
               let videoEpisode, subEp != videoEpisode {
                return []
            }
            scored.append((only, 10))
        }
        return scored
            .sorted {
                if $0.score != $1.score { return $0.score > $1.score }
                return $0.item.name.localizedStandardCompare($1.item.name)
                    == .orderedAscending
            }
            .map(\.item)
    }

    // MARK: - 归一与 token

    static func stem(of name: String) -> String {
        (name as NSString).deletingPathExtension
    }

    /// 归一：小写 + 去分隔符/空白/括号，保留字母数字与 CJK。
    static func normalize(_ text: String) -> String {
        let lowered = text.lowercased()
        return String(lowered.unicodeScalars.filter {
            CharacterSet.alphanumerics.contains($0)
        })
    }

    /// 集号 token：S01E02 → "s1e2"；E02/EP02/第2集 → "e2"。
    /// 季集形态与纯集形态不互认（S01E02 ≠ E02，避免跨季串集；
    /// 双方同为纯集号时才比）。
    static func episodeToken(in stem: String) -> String? {
        let lower = stem.lowercased()
        if let match = firstMatch(#"s(\d{1,2})[\s._-]*e(\d{1,3})"#,
                                  in: lower), match.count == 3,
           let season = Int(match[1]), let episode = Int(match[2]) {
            return "s\(season)e\(episode)"
        }
        if let match = firstMatch(#"(?:^|[\s._\-\[])e(?:p)?(\d{1,3})(?:[\s._\-\]]|$)"#,
                                  in: lower), match.count == 2,
           let episode = Int(match[1]) {
            return "e\(episode)"
        }
        if let match = firstMatch(#"第\s*(\d{1,3})\s*[集话話]"#,
                                  in: lower), match.count == 2,
           let episode = Int(match[1]) {
            return "e\(episode)"
        }
        return nil
    }

    private static func firstMatch(_ pattern: String,
                                   in text: String) -> [String]? {
        guard let regex = try? NSRegularExpression(pattern: pattern) else {
            return nil
        }
        let range = NSRange(text.startIndex..., in: text)
        guard let match = regex.firstMatch(in: text, range: range) else {
            return nil
        }
        return (0..<match.numberOfRanges).map { idx in
            guard let r = Range(match.range(at: idx), in: text) else {
                return ""
            }
            return String(text[r])
        }
    }

    /// 字幕 stem = 视频 stem + 分隔符 + 语言/任意后缀时返回
    /// 语言加分（无语言词也认，如 movie.default.srt，给 0）。
    private static func languageSuffix(subStem: String,
                                       videoStem: String) -> Int? {
        let sub = subStem.lowercased()
        let video = videoStem.lowercased()
        guard sub.hasPrefix(video), sub.count > video.count else {
            return nil
        }
        let rest = String(sub.dropFirst(video.count))
        guard let first = rest.first,
              "._- ".contains(first) else { return nil }
        return languageBonus(in: rest)
    }

    private static let asciiTokenSeparators = CharacterSet(
        charactersIn: ". _-[]()（）【】/+|,&")
    private static let compoundTokenSeparators = CharacterSet(
        charactersIn: ". []()（）【】/+|,")

    private static func languageBonus(in text: String) -> Int {
        let lower = text.lowercased()
        // 复合词（zh-hans / zh_cn / chs&eng）按外层分隔符切段精确匹配，
        // 短 ASCII 词（sc / tc / en / zh / chs / cht / eng）按全分隔符切词精确匹配，
        // 避免 "sc" 命中 Disc/Screen/Scene、"tc" 命中 Watch、"en" 命中 French；
        // 中文多字关键词允许子串匹配（如「简体中文」「中英双语」）。
        let compoundTokens = Set(
            lower.components(separatedBy: compoundTokenSeparators)
                .filter { !$0.isEmpty })
        let wordTokens = Set(
            lower.components(separatedBy: asciiTokenSeparators)
                .filter { !$0.isEmpty })
        for entry in languageBonus {
            let hit = entry.tokens.contains { token in
                if token.unicodeScalars.contains(where: { !$0.isASCII }) {
                    return lower.contains(token)
                }
                if token.contains("-") || token.contains("_") || token.contains("&") {
                    return compoundTokens.contains(token)
                }
                return wordTokens.contains(token)
            }
            if hit { return entry.bonus }
        }
        return 0
    }

    /// 标题前缀共享：归一后前 4 个字符一致（剧名部分），
    /// 防同集号不同剧的字幕串入。
    private static func sharesTitlePrefix(videoStem: String,
                                          subStem: String) -> Bool {
        let a = normalize(videoStem)
        let b = normalize(subStem)
        let prefixLength = min(4, min(a.count, b.count))
        guard prefixLength >= 2 else { return false }
        return a.prefix(prefixLength) == b.prefix(prefixLength)
    }
}

/// 外挂字幕下载+解析（源 subt 直链与网盘同目录共用）。
enum ExternalSubtitleLoader {
    static let maxBytes = 16 * 1024 * 1024

    /// 请求头策略（纯逻辑）：与播放直链同 host 或回环代理时
    /// 全量透传（网盘字幕直链同样需要 __puus/Cookie）；
    /// 跨 host 剥离 Cookie/Authorization 防凭据外泄，
    /// UA/Referer 保留保下载语义。
    static func headers(forSubtitleURL subtitleURL: URL,
                        playURL: URL?,
                        playHeaders: [String: String]) -> [String: String] {
        let subHost = (subtitleURL.host ?? "").lowercased()
        let playHost = (playURL?.host ?? "").lowercased()
        let loopback = ["127.0.0.1", "localhost", "::1"].contains(subHost)
        if loopback || (!subHost.isEmpty && subHost == playHost) {
            return playHeaders
        }
        return playHeaders.filter {
            !["cookie", "authorization"].contains($0.key.lowercased())
        }
    }

    /// 跨 host 重定向请求头剥离（纯逻辑，供 delegate 与单测共用）。
    static func sanitizedRedirectRequest(_ request: URLRequest,
                                         from previousURL: URL?) -> URLRequest? {
        guard let targetURL = request.url,
              let scheme = targetURL.scheme?.lowercased(),
              scheme == "http" || scheme == "https" else {
            return nil
        }
        var forwarded = request
        let oldHost = (previousURL?.host ?? "").lowercased()
        let newHost = (targetURL.host ?? "").lowercased()
        if !oldHost.isEmpty && oldHost != newHost {
            forwarded.setValue(nil, forHTTPHeaderField: "Cookie")
            forwarded.setValue(nil, forHTTPHeaderField: "Authorization")
        }
        return forwarded
    }

    /// 拉取并解析；zip 打包自动解包取字幕条目。
    /// 使用独立 ephemeral 会话：不污染共享 Cookie 罐，跨源重定向剥离
    /// Cookie/Authorization，流式限额 maxBytes 防误命中大文件先 OOM。
    /// 失败/解析为空返回空数组（调用方明示，不静默）。
    static func fetch(url: URL, headers: [String: String],
                      fileName: String) async -> [SubtitleCue] {
        guard let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https" else {
            return []
        }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 20
        configuration.timeoutIntervalForResource = 30
        configuration.httpCookieAcceptPolicy = .never
        configuration.httpShouldSetCookies = false

        var request = URLRequest(url: url)
        request.timeoutInterval = 20
        for (key, value) in headers {
            request.setValue(value, forHTTPHeaderField: key)
        }

        let delegate = BoundedSubtitleDownloadDelegate(maxBytes: maxBytes)
        let session = URLSession(configuration: configuration,
                                 delegate: delegate, delegateQueue: nil)
        let task = session.dataTask(with: request)
        guard let (data, statusCode) = try? await withTaskCancellationHandler(operation: {
            try await withCheckedThrowingContinuation { continuation in
                if delegate.attach(continuation: continuation,
                                   task: task, session: session) {
                    task.resume()
                }
            }
        }, onCancel: {
            delegate.cancel()
        }),
              (200...299).contains(statusCode),
              !data.isEmpty, data.count <= maxBytes else {
            return []
        }
        return parse(data: data, fileName: fileName)
    }

    static func parse(data: Data, fileName: String) -> [SubtitleCue] {
        // zip 魔数 PK\x03\x04（基于 startIndex 兼容 Data 切片）：解包取首个字幕条目。
        let start = data.startIndex
        if data.count > 4,
           data[start] == 0x50,
           data[data.index(after: start)] == 0x4B,
           let extracted = ZipExtractor.extractSubtitle(from: data) {
            return SubtitleParser.parse(data: extracted.data,
                                        fileName: extracted.fileName)
        }
        return SubtitleParser.parse(data: data, fileName: fileName)
    }
}

private final class BoundedSubtitleDownloadDelegate: NSObject, URLSessionDataDelegate {
    private let maxBytes: Int
    private let lock = NSLock()
    private var continuation: CheckedContinuation<(Data, Int), Error>?
    private var task: URLSessionDataTask?
    private var cancelled = false
    private var buffer = Data()
    private var statusCode = 0
    private var exceededLimit = false

    init(maxBytes: Int) {
        self.maxBytes = max(maxBytes, 1)
    }

    func attach(continuation: CheckedContinuation<(Data, Int), Error>,
                task: URLSessionDataTask,
                session: URLSession) -> Bool {
        lock.lock()
        self.task = task
        if cancelled {
            lock.unlock()
            session.invalidateAndCancel()
            continuation.resume(throwing: CancellationError())
            return false
        }
        self.continuation = continuation
        lock.unlock()
        return true
    }

    func cancel() {
        lock.lock()
        cancelled = true
        let activeTask = task
        lock.unlock()
        activeTask?.cancel()
    }

    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest,
                    completionHandler: @escaping (URLRequest?) -> Void) {
        guard let sanitized = ExternalSubtitleLoader.sanitizedRedirectRequest(
            request, from: response.url) else {
            completionHandler(nil)
            task.cancel()
            return
        }
        completionHandler(sanitized)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask,
                    didReceive response: URLResponse,
                    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        let code = (response as? HTTPURLResponse)?.statusCode ?? 0
        if response.expectedContentLength > Int64(maxBytes) {
            lock.lock()
            statusCode = code
            exceededLimit = true
            lock.unlock()
            completionHandler(.cancel)
            return
        }
        lock.lock()
        statusCode = code
        lock.unlock()
        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask,
                    didReceive data: Data) {
        var shouldCancel = false
        lock.lock()
        if buffer.count + data.count > maxBytes {
            exceededLimit = true
            shouldCancel = true
        } else {
            buffer.append(data)
        }
        lock.unlock()
        if shouldCancel {
            dataTask.cancel()
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask,
                    didCompleteWithError error: Error?) {
        session.finishTasksAndInvalidate()
        lock.lock()
        let cont = continuation
        continuation = nil
        let isExceeded = exceededLimit
        let data = buffer
        let code = statusCode
        lock.unlock()
        guard let cont else { return }
        if isExceeded {
            cont.resume(throwing: URLError(.dataLengthExceedsMaximum))
        } else if let error {
            cont.resume(throwing: error)
        } else {
            cont.resume(returning: (data, code))
        }
    }
}

/// 源 play 返回的同目录字幕字段提取（纯逻辑）：TVBox 惯例
/// `subt`，个别源用 `subtitle`；值可为直链字符串或数组
/// （取首个 http）。proxy:// 形态由 CSP 解析层先改写回环
/// 再进来（本函数只认 http/https）。
enum SubtitleURLField {
    static func extract(from dict: [String: Any],
                        stringValue: (Any?) -> String?) -> String? {
        for key in ["subt", "subtitle"] {
            if let text = stringValue(dict[key]),
               isHTTPURL(text) {
                return text
            }
            if let array = dict[key] as? [Any] {
                for element in array {
                    if let text = stringValue(element), isHTTPURL(text) {
                        return text
                    }
                }
            }
        }
        return nil
    }

    static func isHTTPURL(_ text: String) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return (trimmed.hasPrefix("http://") || trimmed.hasPrefix("https://"))
            && URL(string: trimmed) != nil
    }
}

/// 网盘浏览页交给播放器的同目录字幕上下文：候选已按匹配度
/// 排序，load 依次尝试下载解析；无候选时 load 返回 .none，
/// 播放器明示「同目录未找到字幕」。
struct CloudSubtitleContext {
    enum Outcome {
        case loaded(fileName: String, cues: [SubtitleCue])
        case none
        case failed(fileName: String)
    }
    /// 候选文件名（日志/明示用，不含直链）。
    var candidateNames: [String]
    var load: () async -> Outcome
}

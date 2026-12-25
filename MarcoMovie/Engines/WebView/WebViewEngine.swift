import Foundation
import WebKit

// MARK: - WebView 嗅探源引擎（WKWebView，系统框架零依赖）
//
// 配置语义：`config.api` = 站点首页地址；`config.ext` = JSON 规则 /
// 注入脚本 / 规则或脚本的 URL（见 WebViewRule）；`config.headers` 的
// User-Agent 用作 WebView UA，其余头加在首个请求上（WKWebView 后续
// 导航不保留自定义头，这是平台限制）。
//
// 并发模型：全部会话经 WebViewSessionRunner 在主线程串行执行
// （WKWebView 必须主线程操作；串行也避免多源同时嗅探抢资源），
// 每次调用有硬超时（默认 30s），超时/失败明确抛 EngineError。
//
// 嗅探：documentStart 注入 __mmBridge + 钩子（video/source、fetch、XHR、
// performance、DOM 链接，含子 frame），Swift 侧按 WebViewSniffLogic
// 评分取舍；高分候选短暂等待更优者后提前返回，无候选等到超时。
// 静态 `sniff(url:headers:)` 供 JS/drpy/CSP 等引擎 parse=1 时复用。

final class WebViewEngine: SourceEngine {
    let kind: SourceKind = .webView

    /// 无 UA 配置时的默认 UA：移动 Safari（多数站对移动 UA 给 HTML5 播放器直链）。
    static let defaultUserAgent =
        "Mozilla/5.0 (iPhone; CPU iPhone OS 17_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.0 Mobile/15E148 Safari/604.1"

    private let callTimeout: TimeInterval

    init(callTimeout: TimeInterval = 30) {
        self.callTimeout = callTimeout
    }

    // MARK: - 静态嗅探（parse=1 复用入口）

    /// 加载页面嗅探媒体直链。url 本身已是直链时直接返回，不开 WebView。
    /// 返回 headers 带 Referer（页面地址）/UA，及站点 Cookie（若有）。
    static func sniff(url: String,
                      headers: [String: String] = [:],
                      timeout: TimeInterval = 30) async throws -> PlayResult {
        let trimmed = url.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix("http://") || trimmed.hasPrefix("https://"),
              let pageURL = URL(string: trimmed) else {
            throw EngineError.invalidConfig("嗅探地址不是 http(s) URL（\(SensitiveDataRedactor.displayHost(for: trimmed))）")
        }
        let userAgent = WebViewSniffLogic.userAgent(in: headers) ?? defaultUserAgent
        if WebViewSniffLogic.isDirectMediaURL(trimmed) {
            return PlayResult(
                url: trimmed,
                headers: WebViewSniffLogic.mergedPlayHeaders(
                    base: headers, pageURL: nil, userAgent: userAgent),
                format: WebViewSniffLogic.mediaFormat(for: trimmed))
        }
        let outcome = try await WebViewSessionRunner.shared.run {
            let session = WebPageSession(mode: .sniff, cfgJSON: "{}", customScript: nil,
                                         timeout: timeout)
            return try await session.run(url: pageURL, headers: headers, userAgent: userAgent)
        }
        guard case .sniffed(let mediaURL, let finalPage, let cookieHeader) = outcome else {
            throw EngineError.parse("WebView 嗅探返回了非预期结果")
        }
        var playHeaders = WebViewSniffLogic.mergedPlayHeaders(
            base: headers, pageURL: finalPage, userAgent: userAgent)
        if let cookieHeader, !cookieHeader.isEmpty,
           !playHeaders.keys.contains(where: { $0.caseInsensitiveCompare("Cookie") == .orderedSame }) {
            playHeaders["Cookie"] = cookieHeader
        }
        AppLogger.shared.log("WEBVIEW", "sniff 成功 page=\(finalPage) media=\(mediaURL.prefix(120))")
        return PlayResult(url: mediaURL, headers: playHeaders,
                          format: WebViewSniffLogic.mediaFormat(for: mediaURL))
    }

    // MARK: - SourceEngine

    func home(config: SourceConfig) async throws -> (categories: [MediaCategory], items: [MediaItem]) {
        let rule = try await resolveRule(config: config)
        let base = try apiURL(config: config)
        let url = rule.homeURL.flatMap { URL(string: $0, relativeTo: base)?.absoluteURL } ?? base
        let (root, _) = try await extract(config: config, rule: rule, url: url,
                                          mode: "home", timeout: callTimeout)
        let categories = rule.categories.isEmpty
            ? WebViewExtraction.categories(from: root) : rule.categories
        let items = WebViewExtraction.items(from: root)
        AppLogger.shared.log("WEBVIEW", "home 源=\(config.name) 分类=\(categories.count) 条目=\(items.count)")
        if categories.isEmpty && items.isEmpty {
            throw EngineError.emptyResult("WebView 源「\(config.name)」首页未提取到分类和条目（可能需要 ext 规则）")
        }
        return (categories, items)
    }

    func category(config: SourceConfig, categoryId: String, page: Int) async throws -> [MediaItem] {
        let rule = try await resolveRule(config: config)
        let base = try apiURL(config: config)
        guard let url = rule.categoryURL(categoryId: categoryId, page: max(page, 1), base: base) else {
            throw EngineError.invalidConfig("分类地址无法解析：\(categoryId)")
        }
        let (root, _) = try await extract(config: config, rule: rule, url: url,
                                          mode: "category", timeout: callTimeout)
        let items = WebViewExtraction.items(from: root)
        AppLogger.shared.log("WEBVIEW", "category 源=\(config.name) id=\(categoryId.prefix(80)) pg=\(page) 条目=\(items.count)")
        return items
    }

    func search(config: SourceConfig, keyword: String, page: Int) async throws -> [MediaItem] {
        let trimmed = keyword.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw EngineError.invalidConfig("搜索关键词为空")
        }
        let rule = try await resolveRule(config: config)
        let base = try apiURL(config: config)
        let pg = max(page, 1)
        var candidates: [URL] = []
        if let ruled = rule.searchURL(keyword: trimmed, page: pg, base: base) {
            candidates = [ruled]
        } else {
            // 无规则时按常见站型猜搜索地址，逐个试到有结果为止。
            let encoded = trimmed.addingPercentEncoding(
                withAllowedCharacters: .alphanumerics.union(CharacterSet(charactersIn: "-._~"))) ?? trimmed
            let origin = "\(base.scheme ?? "https")://\(base.host ?? "")"
                + (base.port.map { ":\($0)" } ?? "")
            for path in ["/index.php/vod/search.html?wd=\(encoded)",
                         "/search/\(encoded).html",
                         "/?s=\(encoded)"] {
                if let url = URL(string: origin + path) { candidates.append(url) }
            }
        }
        let deadline = Date().addingTimeInterval(callTimeout)
        var lastError: Error?
        for url in candidates {
            let remaining = deadline.timeIntervalSinceNow
            guard remaining > 3 else { break }
            do {
                let (root, _) = try await extract(
                    config: config, rule: rule, url: url, mode: "search",
                    timeout: min(remaining, 15))
                let items = WebViewExtraction.items(from: root)
                AppLogger.shared.log("WEBVIEW", "search 源=\(config.name) wd=\(trimmed) url=\(url.absoluteString.prefix(100)) 条目=\(items.count)")
                if !items.isEmpty { return items }
            } catch {
                lastError = error
                AppLogger.shared.log("WEBVIEW", "search 候选失败 host=\(url.host ?? "local") err=\(error.localizedDescription)")
            }
        }
        if let lastError, candidates.count == 1 { throw lastError }
        return []
    }

    func detail(config: SourceConfig, itemId: String) async throws -> MediaDetail {
        let rule = try await resolveRule(config: config)
        let base = try apiURL(config: config)
        guard let url = rule.detailURL(itemId: itemId, base: base) else {
            throw EngineError.invalidConfig("详情地址无法解析：\(itemId)")
        }
        let (root, pageURL) = try await extract(config: config, rule: rule, url: url,
                                                mode: "detail", timeout: callTimeout)
        let detail = WebViewExtraction.detail(from: root, fallbackId: itemId, pageURL: pageURL)
        let episodeCount = detail.lines.reduce(0) { $0 + $1.episodes.count }
        AppLogger.shared.log("WEBVIEW", "detail 源=\(config.name) 线路=\(detail.lines.count) 分集=\(episodeCount)")
        return detail
    }

    func play(config: SourceConfig, episode: PlayEpisode) async throws -> PlayResult {
        let hint = episode.urlHint.trimmingCharacters(in: .whitespacesAndNewlines)
        // ext 里的 headers/UA 参与播放头；ext 为 URL 时不为此多下载一次。
        let rule = WebViewRule.parse(ext: config.ext)
        var headers = config.headers
        for (key, value) in rule.headers { headers[key] = value }
        if let ua = rule.userAgent, WebViewSniffLogic.userAgent(in: headers) == nil {
            headers["User-Agent"] = ua
        }
        if WebViewSniffLogic.isDirectMediaURL(hint) {
            let userAgent = WebViewSniffLogic.userAgent(in: headers) ?? Self.defaultUserAgent
            return PlayResult(
                url: hint,
                headers: WebViewSniffLogic.mergedPlayHeaders(
                    base: headers, pageURL: nil, userAgent: userAgent),
                format: WebViewSniffLogic.mediaFormat(for: hint))
        }
        // 相对地址按站点首页解析后再嗅探。
        let target: String
        if hint.hasPrefix("http://") || hint.hasPrefix("https://") {
            target = hint
        } else if let base = try? apiURL(config: config),
                  let resolved = URL(string: hint, relativeTo: base)?.absoluteURL {
            target = resolved.absoluteString
        } else {
            throw EngineError.invalidConfig("播放地址不是 http(s) URL（\(SensitiveDataRedactor.displayHost(for: hint))）")
        }
        AppLogger.shared.log("WEBVIEW", "play 嗅探 源=\(config.name) 集=\(episode.title) page=\(target.prefix(120))")
        return try await Self.sniff(url: target, headers: headers, timeout: callTimeout)
    }

    // MARK: - 内部

    private func apiURL(config: SourceConfig) throws -> URL {
        let api = config.api.trimmingCharacters(in: .whitespacesAndNewlines)
        guard api.hasPrefix("http://") || api.hasPrefix("https://"),
              let url = URL(string: api) else {
            throw EngineError.invalidConfig("WebView 源「\(config.name)」api 不是站点首页 URL（\(SensitiveDataRedactor.displayHost(for: api))）")
        }
        return url
    }

    /// ext 解析：http(s) 单行 URL 先下载（6h 缓存）再按 JSON/脚本解析。
    private func resolveRule(config: SourceConfig) async throws -> WebViewRule {
        let ext = (config.ext ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let looksLikeURL = (ext.hasPrefix("http://") || ext.hasPrefix("https://"))
            && !ext.contains(where: { $0.isWhitespace }) && ext.count < 2048
        guard looksLikeURL, let url = URL(string: ext) else {
            return WebViewRule.parse(ext: config.ext)
        }
        if let cached = Self.ruleCacheGet(url.absoluteString) {
            return WebViewRule.parse(ext: cached)
        }
        do {
            let text = try await HTTPClient.shared.getString(url: url, headers: config.headers)
            Self.ruleCacheSet(url.absoluteString, text)
            AppLogger.shared.log("WEBVIEW", "ext 规则已下载 源=\(config.name) url=\(ext.prefix(100))")
            return WebViewRule.parse(ext: text)
        } catch {
            throw EngineError.network("WebView 源「\(config.name)」ext 规则下载失败：\(error.localizedDescription)")
        }
    }

    private static var ruleCache: [String: (date: Date, text: String)] = [:]
    private static let ruleCacheLock = NSLock()

    private static func ruleCacheGet(_ key: String) -> String? {
        ruleCacheLock.lock()
        defer { ruleCacheLock.unlock() }
        guard let entry = ruleCache[key], Date().timeIntervalSince(entry.date) < 6 * 3600 else {
            return nil
        }
        return entry.text
    }

    private static func ruleCacheSet(_ key: String, _ text: String) {
        ruleCacheLock.lock()
        defer { ruleCacheLock.unlock() }
        ruleCache[key] = (Date(), text)
    }

    private func extract(config: SourceConfig,
                         rule: WebViewRule,
                         url: URL,
                         mode: String,
                         timeout: TimeInterval) async throws -> (root: [String: Any], pageURL: String) {
        var headers = config.headers
        for (key, value) in rule.headers { headers[key] = value }
        let userAgent = rule.userAgent
            ?? WebViewSniffLogic.userAgent(in: headers)
            ?? Self.defaultUserAgent
        let cfg = rule.extractionConfig(mode: mode)
        let cfgJSON = (try? JSONSerialization.data(withJSONObject: cfg))
            .flatMap { String(data: $0, encoding: .utf8) } ?? "{}"
        let outcome = try await WebViewSessionRunner.shared.run {
            let session = WebPageSession(mode: .extract, cfgJSON: cfgJSON,
                                         customScript: rule.script, timeout: timeout)
            return try await session.run(url: url, headers: headers, userAgent: userAgent)
        }
        guard case .extracted(let json, let pageURL) = outcome else {
            throw EngineError.parse("WebView 提取返回了非预期结果")
        }
        return (try WebViewExtraction.parseRoot(json), pageURL)
    }

    // MARK: 测试钩子（合成 HTML，不访问网络）

    static func _testExtract(html: String, mode: String,
                             rule: WebViewRule) async throws -> [String: Any] {
        let cfgJSON = (try? JSONSerialization.data(withJSONObject: rule.extractionConfig(mode: mode)))
            .flatMap { String(data: $0, encoding: .utf8) } ?? "{}"
        let outcome = try await WebViewSessionRunner.shared.run {
            let session = WebPageSession(mode: .extract, cfgJSON: cfgJSON,
                                         customScript: rule.script, timeout: 15)
            return try await session.run(html: html,
                                         baseURL: URL(string: "https://fixture.local/")!,
                                         userAgent: defaultUserAgent)
        }
        guard case .extracted(let json, _) = outcome else {
            throw EngineError.parse("测试提取返回了非预期结果")
        }
        return try WebViewExtraction.parseRoot(json)
    }

    static func _testSniff(html: String) async throws -> String {
        let outcome = try await WebViewSessionRunner.shared.run {
            let session = WebPageSession(mode: .sniff, cfgJSON: "{}", customScript: nil,
                                         timeout: 15)
            return try await session.run(html: html,
                                         baseURL: URL(string: "https://fixture.local/")!,
                                         userAgent: defaultUserAgent)
        }
        guard case .sniffed(let mediaURL, _, _) = outcome else {
            throw EngineError.parse("测试嗅探返回了非预期结果")
        }
        return mediaURL
    }
}

// MARK: - 主线程串行执行器

/// 所有 WebView 会话排队串行：支持调用方取消立即释放队列，并复用预编译规则与暖 WebView 池。
@MainActor
final class WebViewSessionRunner {
    static let shared = WebViewSessionRunner()
    private var tail: Task<Void, Never>?

    func run<T>(_ work: @escaping @MainActor () async throws -> T) async throws -> T {
        let previous = tail
        let task = Task { @MainActor () async throws -> T in
            await previous?.value
            try Task.checkCancellation()
            return try await work()
        }
        tail = Task { _ = try? await task.value }
        return try await withTaskCancellationHandler {
            try await task.value
        } onCancel: {
            task.cancel()
        }
    }
}

/// WKContentRuleList 静态编译缓存 + 暖 WKWebView 复用池（省去 400~800ms 进程冷启动，
/// 并从 WebKit 底层拦截无用图片/字体/样式与常见广告域名）。
@MainActor
private final class WebViewResourcePool {
    static let shared = WebViewResourcePool()

    private var extractRuleList: WKContentRuleList?
    private var sniffRuleList: WKContentRuleList?
    private var didAttemptRules = false
    private var pooledExtractView: WKWebView?
    private var pooledSniffView: WKWebView?

    private static let extractRulesJSON = """
    [
      {"trigger":{"url-filter":".*","resource-type":["image","font","style-sheet","media"]},"action":{"type":"block"}},
      {"trigger":{"url-filter":".*doubleclick\\\\.net.*"},"action":{"type":"block"}},
      {"trigger":{"url-filter":".*googlesyndication\\\\.com.*"},"action":{"type":"block"}},
      {"trigger":{"url-filter":".*google-analytics\\\\.com.*"},"action":{"type":"block"}},
      {"trigger":{"url-filter":".*googletagmanager\\\\.com.*"},"action":{"type":"block"}},
      {"trigger":{"url-filter":".*cnzz\\\\.com.*"},"action":{"type":"block"}},
      {"trigger":{"url-filter":".*hm\\\\.baidu\\\\.com.*"},"action":{"type":"block"}},
      {"trigger":{"url-filter":".*umeng\\\\.com.*"},"action":{"type":"block"}},
      {"trigger":{"url-filter":".*51\\\\.la.*"},"action":{"type":"block"}}
    ]
    """

    private static let sniffRulesJSON = """
    [
      {"trigger":{"url-filter":".*","resource-type":["image","font"]},"action":{"type":"block"}},
      {"trigger":{"url-filter":".*doubleclick\\\\.net.*"},"action":{"type":"block"}},
      {"trigger":{"url-filter":".*googlesyndication\\\\.com.*"},"action":{"type":"block"}},
      {"trigger":{"url-filter":".*google-analytics\\\\.com.*"},"action":{"type":"block"}},
      {"trigger":{"url-filter":".*googletagmanager\\\\.com.*"},"action":{"type":"block"}},
      {"trigger":{"url-filter":".*cnzz\\\\.com.*"},"action":{"type":"block"}},
      {"trigger":{"url-filter":".*hm\\\\.baidu\\\\.com.*"},"action":{"type":"block"}},
      {"trigger":{"url-filter":".*umeng\\\\.com.*"},"action":{"type":"block"}},
      {"trigger":{"url-filter":".*51\\\\.la.*"},"action":{"type":"block"}}
    ]
    """

    func ensureRulesCompiled() async {
        guard !didAttemptRules else { return }
        didAttemptRules = true
        let store = WKContentRuleListStore.default()
        if let compiled = await compile(store: store, id: "mm-block-extract-v1", json: Self.extractRulesJSON) {
            extractRuleList = compiled
        }
        if let compiled = await compile(store: store, id: "mm-block-sniff-v1", json: Self.sniffRulesJSON) {
            sniffRuleList = compiled
        }
    }

    private func compile(store: WKContentRuleListStore?, id: String, json: String) async -> WKContentRuleList? {
        guard let store else { return nil }
        return await withCheckedContinuation { cont in
            store.compileContentRuleList(forIdentifier: id, encodedContentRuleList: json) { list, _ in
                cont.resume(returning: list)
            }
        }
    }

    func checkout(mode: WebPageSession.Mode, handler: WKScriptMessageHandler) async -> WKWebView {
        await ensureRulesCompiled()
        let existing = (mode == .extract) ? pooledExtractView : pooledSniffView
        if let existing {
            if mode == .extract { pooledExtractView = nil } else { pooledSniffView = nil }
            let controller = existing.configuration.userContentController
            controller.removeScriptMessageHandler(forName: WebViewScripts.bridgeName)
            controller.add(handler, name: WebViewScripts.bridgeName)
            return existing
        }
        let configuration = WKWebViewConfiguration()
        configuration.allowsInlineMediaPlayback = true
        configuration.mediaTypesRequiringUserActionForPlayback = []
        configuration.websiteDataStore = .default()
        let controller = configuration.userContentController
        controller.add(handler, name: WebViewScripts.bridgeName)
        controller.addUserScript(WKUserScript(
            source: WebViewScripts.bridgeScript,
            injectionTime: .atDocumentStart,
            forMainFrameOnly: false))
        if mode == .extract, let extractRuleList {
            controller.add(extractRuleList)
        } else if mode == .sniff, let sniffRuleList {
            controller.add(sniffRuleList)
        }
        return WKWebView(frame: CGRect(x: 0, y: 0, width: 390, height: 844),
                         configuration: configuration)
    }

    func checkin(_ webView: WKWebView, mode: WebPageSession.Mode) {
        webView.stopLoading()
        webView.navigationDelegate = nil
        webView.uiDelegate = nil
        webView.configuration.userContentController
            .removeScriptMessageHandler(forName: WebViewScripts.bridgeName)
        // 清空残留页面/视频音频解码器，保留 WebContent 进程热态供下次复用。
        webView.loadHTMLString("", baseURL: nil)
        if mode == .extract {
            if pooledExtractView == nil { pooledExtractView = webView }
        } else {
            if pooledSniffView == nil { pooledSniffView = webView }
        }
    }
}

// MARK: - 单次页面会话

enum WebPageOutcome {
    case extracted(json: String, pageURL: String)
    case sniffed(url: String, pageURL: String, cookieHeader: String?)
}

/// 一次页面加载会话：嗅探或提取，恰好 resume 一次。
/// 全部状态只在主线程触碰（delegate 回调与定时器均回主线程）。
@MainActor
final class WebPageSession: NSObject {
    enum Mode { case sniff, extract }

    private let mode: Mode
    private let cfgJSON: String
    private let customScript: String?
    private let timeout: TimeInterval

    private var webView: WKWebView?
    private var continuation: CheckedContinuation<WebPageOutcome, Error>?
    private var finished = false
    private var startedAt = Date()
    private var deadlineTask: Task<Void, Never>?
    private var pollTask: Task<Void, Never>?
    private var graceTask: Task<Void, Never>?

    // 嗅探状态
    private var candidates: [(url: String, source: String)] = []
    private var bestScore = 0
    private var candidatePageURL: String?

    // 提取状态
    private var extractionStarted = false
    private var customScriptTried = false
    private var extractionAttempts = 0

    init(mode: Mode, cfgJSON: String, customScript: String?, timeout: TimeInterval) {
        self.mode = mode
        self.cfgJSON = cfgJSON
        self.customScript = customScript
        self.timeout = timeout
        super.init()
    }

    func run(url: URL, headers: [String: String], userAgent: String) async throws -> WebPageOutcome {
        var request = URLRequest(url: url)
        request.timeoutInterval = timeout
        for (key, value) in headers
        where key.caseInsensitiveCompare("User-Agent") != .orderedSame {
            request.setValue(value, forHTTPHeaderField: key)
        }
        return try await run(userAgent: userAgent) { webView in
            webView.load(request)
        }
    }

    func run(html: String, baseURL: URL, userAgent: String) async throws -> WebPageOutcome {
        try await run(userAgent: userAgent) { webView in
            webView.loadHTMLString(html, baseURL: baseURL)
        }
    }

    private func run(userAgent: String,
                     load: @escaping (WKWebView) -> Void) async throws -> WebPageOutcome {
        startedAt = Date()
        let webView = await WebViewResourcePool.shared.checkout(mode: mode, handler: self)
        webView.customUserAgent = userAgent
        webView.navigationDelegate = self
        webView.uiDelegate = self
        self.webView = webView

        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                if Task.isCancelled {
                    WebViewResourcePool.shared.checkin(webView, mode: mode)
                    self.webView = nil
                    continuation.resume(throwing: CancellationError())
                    return
                }
                self.continuation = continuation
                deadlineTask = Task { @MainActor [weak self] in
                    try? await Task.sleep(nanoseconds: UInt64((self?.timeout ?? 30) * 1_000_000_000))
                    guard !Task.isCancelled else { return }
                    self?.handleDeadline()
                }
                if mode == .sniff {
                    pollTask = Task { @MainActor [weak self] in
                        while !Task.isCancelled {
                            try? await Task.sleep(nanoseconds: 1_200_000_000)
                            guard !Task.isCancelled, let self, !self.finished else { return }
                            self.evaluateScanAndPlay()
                        }
                    }
                }
                load(webView)
            }
        } onCancel: {
            Task { @MainActor [weak self] in
                self?.finish(.failure(CancellationError()))
            }
        }
    }

    // MARK: 完成/清理

    private func finish(_ result: Result<WebPageOutcome, Error>) {
        guard !finished else { return }
        finished = true
        deadlineTask?.cancel()
        pollTask?.cancel()
        graceTask?.cancel()
        if let webView {
            WebViewResourcePool.shared.checkin(webView, mode: mode)
        }
        webView = nil
        let continuation = self.continuation
        self.continuation = nil
        continuation?.resume(with: result)
    }

    private func handleDeadline() {
        guard !finished else { return }
        if mode == .sniff, let best = WebViewSniffLogic.bestCandidate(candidates) {
            finishSniff(url: best.url)
            return
        }
        let what = mode == .sniff ? "嗅探" : "页面提取"
        finish(.failure(EngineError.network(
            "WebView \(what)超时（\(Int(timeout))s），候选 \(candidates.count) 个")))
    }

    /// 嗅探成功：立刻停止继续加载，取站点 Cookie 后归还 WebView 池并 resume。
    private func finishSniff(url: String) {
        guard !finished else { return }
        let pageURL = webView?.url?.absoluteString ?? candidatePageURL ?? ""
        webView?.stopLoading()
        guard let cookieStore = webView?.configuration.websiteDataStore.httpCookieStore,
              let host = URL(string: url)?.host else {
            finish(.success(.sniffed(url: url, pageURL: pageURL, cookieHeader: nil)))
            return
        }
        // 先占位防重复完成，Cookie 回调里真正 resume。
        finished = true
        deadlineTask?.cancel()
        pollTask?.cancel()
        graceTask?.cancel()
        let webView = self.webView
        let mode = self.mode
        self.webView = nil
        cookieStore.getAllCookies { [weak self] cookies in
            MainActor.assumeIsolated {
                guard let self else {
                    if let webView { WebViewResourcePool.shared.checkin(webView, mode: mode) }
                    return
                }
                let matched = cookies.filter { cookie in
                    let domain = cookie.domain.hasPrefix(".")
                        ? String(cookie.domain.dropFirst()) : cookie.domain
                    return host == domain || host.hasSuffix("." + domain)
                }
                let header = matched.isEmpty ? nil
                    : matched.map { "\($0.name)=\($0.value)" }.joined(separator: "; ")
                if let webView {
                    WebViewResourcePool.shared.checkin(webView, mode: mode)
                }
                let continuation = self.continuation
                self.continuation = nil
                continuation?.resume(returning: .sniffed(
                    url: url, pageURL: pageURL, cookieHeader: header))
            }
        }
    }

    // MARK: 嗅探

    private func recordCandidate(url: String, source: String, page: String?) {
        guard mode == .sniff, !finished else { return }
        let value = WebViewSniffLogic.score(candidateURL: url, source: source)
        guard value > 0 else { return }
        candidates.append((url, source))
        if let page, !page.isEmpty { candidatePageURL = page }
        AppLogger.shared.log("WEBVIEW", "候选 score=\(value) source=\(source) url=\(url.prefix(120))")
        guard value > bestScore else { return }
        bestScore = value
        // 明确命中的高分直链（.m3u8/.mp4 via video/source/fetch/xhr/navigation，score >= 75）
        // 仅等待 150ms 收尾即立刻返回，消除原先 0.8~2.5s 空等。
        let delay: TimeInterval?
        switch value {
        case 75...: delay = 0.15
        case 60...: delay = 0.6
        case 40...: delay = 2.0
        default: delay = nil
        }
        guard let delay else { return }
        graceTask?.cancel()
        graceTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
            guard !Task.isCancelled, let self, !self.finished,
                  let best = WebViewSniffLogic.bestCandidate(self.candidates) else { return }
            self.finishSniff(url: best.url)
        }
    }

    private func evaluateScanAndPlay() {
        webView?.evaluateJavaScript(
            "window.__mmScan && window.__mmScan(); window.__mmTryPlay && window.__mmTryPlay();",
            completionHandler: nil)
    }

    // MARK: 提取

    private func beginExtraction() {
        guard mode == .extract, !finished, !extractionStarted else { return }
        extractionStarted = true
        // 资源拦截后 DOM 更快就绪，等待 200ms 即可尝试提取（空结果仍会自动等待重试）。
        graceTask?.cancel()
        graceTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 200_000_000)
            guard !Task.isCancelled else { return }
            self?.performExtraction()
        }
    }

    private func performExtraction() {
        guard !finished else { return }
        if let customScript, !customScript.isEmpty, !customScriptTried {
            customScriptTried = true
            evaluateCustomScript(customScript)
            return
        }
        evaluateExtraction()
    }

    private func evaluateCustomScript(_ script: String) {
        guard let webView else { return }
        webView.callAsyncJavaScript(
            script, arguments: ["cfgJSON": cfgJSON], in: nil, in: .page,
            completionHandler: { [weak self] (result: Result<Any, Error>) in
            MainActor.assumeIsolated {
                guard let self, !self.finished else { return }
                switch result {
                case .success(let value):
                    if let json = Self.jsonString(from: value) {
                        self.finish(.success(.extracted(
                            json: json,
                            pageURL: self.webView?.url?.absoluteString ?? "")))
                    } else {
                        // 脚本可能异步经 __mmBridge 回传，给 2.5s 宽限后回落通用提取。
                        self.graceTask?.cancel()
                        self.graceTask = Task { @MainActor [weak self] in
                            try? await Task.sleep(nanoseconds: 2_500_000_000)
                            guard !Task.isCancelled else { return }
                            self?.evaluateExtraction()
                        }
                    }
                case .failure(let error):
                    AppLogger.shared.log("WEBVIEW", "自定义脚本执行失败，回落通用提取：\(error.localizedDescription)")
                    self.evaluateExtraction()
                }
            }
        })
    }

    private func evaluateExtraction() {
        guard let webView, !finished else { return }
        extractionAttempts += 1
        webView.callAsyncJavaScript(
            WebViewScripts.extractionBody, arguments: ["cfgJSON": cfgJSON],
            in: nil, in: .page,
            completionHandler: { [weak self] (result: Result<Any, Error>) in
            MainActor.assumeIsolated {
                guard let self, !self.finished else { return }
                switch result {
                case .success(let value):
                    guard let json = value as? String else {
                        self.finish(.failure(EngineError.parse("WebView 提取脚本未返回 JSON")))
                        return
                    }
                    // 空结果且还有时间：等 SPA 渲染后重试一次。
                    let root = try? WebViewExtraction.parseRoot(json)
                    let elapsed = Date().timeIntervalSince(self.startedAt)
                    if let root, WebViewExtraction.isEmpty(root),
                       self.extractionAttempts < 2, elapsed + 3 < self.timeout {
                        self.graceTask?.cancel()
                        self.graceTask = Task { @MainActor [weak self] in
                            try? await Task.sleep(nanoseconds: 1_800_000_000)
                            guard !Task.isCancelled else { return }
                            self?.evaluateExtraction()
                        }
                        return
                    }
                    self.finish(.success(.extracted(
                        json: json,
                        pageURL: self.webView?.url?.absoluteString ?? "")))
                case .failure(let error):
                    if self.extractionAttempts < 2 {
                        self.graceTask?.cancel()
                        self.graceTask = Task { @MainActor [weak self] in
                            try? await Task.sleep(nanoseconds: 1_000_000_000)
                            guard !Task.isCancelled else { return }
                            self?.evaluateExtraction()
                        }
                    } else {
                        self.finish(.failure(EngineError.parse(
                            "WebView 提取脚本执行失败：\(error.localizedDescription)")))
                    }
                }
            }
        })
    }

    /// JS 返回值 → JSON 字符串（String 原样，dict/array 序列化，其余 nil）。
    private static func jsonString(from value: Any?) -> String? {
        switch value {
        case let string as String:
            return string.isEmpty ? nil : string
        case let dict as [String: Any]:
            return (try? JSONSerialization.data(withJSONObject: dict))
                .flatMap { String(data: $0, encoding: .utf8) }
        case let array as [Any]:
            return (try? JSONSerialization.data(withJSONObject: array))
                .flatMap { String(data: $0, encoding: .utf8) }
        default:
            return nil
        }
    }
}

// MARK: - WKScriptMessageHandler（__mmBridge）

extension WebPageSession: WKScriptMessageHandler {
    nonisolated func userContentController(_ userContentController: WKUserContentController,
                                           didReceive message: WKScriptMessage) {
        MainActor.assumeIsolated {
            guard message.name == WebViewScripts.bridgeName,
                  let body = message.body as? [String: Any],
                  let type = body["type"] as? String else { return }
            switch type {
            case "candidate":
                if let url = body["url"] as? String {
                    recordCandidate(url: url,
                                    source: body["source"] as? String ?? "dom",
                                    page: body["page"] as? String)
                }
            case "extract":
                guard mode == .extract, !finished,
                      let json = Self.jsonString(from: body["data"]) else { return }
                finish(.success(.extracted(
                    json: json, pageURL: webView?.url?.absoluteString ?? "")))
            case "log":
                if let text = body["message"] as? String {
                    AppLogger.shared.log("WEBVIEW-JS", text)
                }
            default:
                break
            }
        }
    }
}

// MARK: - WKNavigationDelegate

extension WebPageSession: WKNavigationDelegate {
    nonisolated func webView(_ webView: WKWebView,
                             decidePolicyFor navigationAction: WKNavigationAction,
                             decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
        MainActor.assumeIsolated {
            guard let url = navigationAction.request.url else {
                decisionHandler(.allow)
                return
            }
            // 直接导航到媒体直链（重定向/点击播放）：记为候选并拦截，
            // 避免 WebView 把直链当页面加载。
            if WebViewSniffLogic.isDirectMediaURL(url.absoluteString) {
                if mode == .sniff {
                    recordCandidate(url: url.absoluteString, source: "navigation",
                                    page: webView.url?.absoluteString)
                    decisionHandler(.cancel)
                    if let best = WebViewSniffLogic.bestCandidate(candidates) {
                        finishSniff(url: best.url)
                    }
                    return
                }
                decisionHandler(.cancel)
                return
            }
            // 新窗口/弹窗（多为广告）：拦截，不让它顶掉当前页。
            if navigationAction.targetFrame == nil {
                decisionHandler(.cancel)
                return
            }
            decisionHandler(.allow)
        }
    }

    nonisolated func webView(_ webView: WKWebView,
                             decidePolicyFor navigationResponse: WKNavigationResponse,
                             decisionHandler: @escaping (WKNavigationResponsePolicy) -> Void) {
        MainActor.assumeIsolated {
            let mime = (navigationResponse.response.mimeType ?? "").lowercased()
            let isMedia = mime.hasPrefix("video/")
                || mime == "application/vnd.apple.mpegurl"
                || mime == "application/x-mpegurl"
                || mime == "application/dash+xml"
                || mime == "application/octet-stream"
                    && WebViewSniffLogic.isDirectMediaURL(
                        navigationResponse.response.url?.absoluteString ?? "")
            if isMedia, mode == .sniff, let url = navigationResponse.response.url {
                recordCandidate(url: url.absoluteString, source: "navigation",
                                page: webView.url?.absoluteString)
                decisionHandler(.cancel)
                if let best = WebViewSniffLogic.bestCandidate(candidates) {
                    finishSniff(url: best.url)
                }
                return
            }
            decisionHandler(.allow)
        }
    }

    nonisolated func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        MainActor.assumeIsolated {
            guard !finished else { return }
            if mode == .sniff {
                evaluateScanAndPlay()
            } else {
                beginExtraction()
            }
        }
    }

    nonisolated func webView(_ webView: WKWebView,
                             didFailProvisionalNavigation navigation: WKNavigation!,
                             withError error: Error) {
        MainActor.assumeIsolated { handleNavigationFailure(error) }
    }

    nonisolated func webView(_ webView: WKWebView,
                             didFail navigation: WKNavigation!,
                             withError error: Error) {
        MainActor.assumeIsolated { handleNavigationFailure(error) }
    }

    private func handleNavigationFailure(_ error: Error) {
        guard !finished else { return }
        let nsError = error as NSError
        // 主动拦截直链/弹窗触发的取消不算失败。
        if nsError.code == NSURLErrorCancelled { return }
        if mode == .sniff, let best = WebViewSniffLogic.bestCandidate(candidates) {
            finishSniff(url: best.url)
            return
        }
        // 提取模式下页面可能已部分渲染，尝试提取一次再报错。
        if mode == .extract, !extractionStarted {
            AppLogger.shared.log("WEBVIEW", "导航失败仍尝试提取：\(error.localizedDescription)")
            beginExtraction()
            return
        }
        finish(.failure(EngineError.network("WebView 页面加载失败：\(error.localizedDescription)")))
    }
}

// MARK: - WKUIDelegate

extension WebPageSession: WKUIDelegate {
    nonisolated func webView(_ webView: WKWebView,
                             createWebViewWith configuration: WKWebViewConfiguration,
                             for navigationAction: WKNavigationAction,
                             windowFeatures: WKWindowFeatures) -> WKWebView? {
        MainActor.assumeIsolated {
            if let url = navigationAction.request.url,
               WebViewSniffLogic.isDirectMediaURL(url.absoluteString) {
                recordCandidate(url: url.absoluteString, source: "navigation",
                                page: webView.url?.absoluteString)
            }
            return nil
        }
    }

    nonisolated func webView(_ webView: WKWebView,
                             runJavaScriptAlertPanelWithMessage message: String,
                             initiatedByFrame frame: WKFrameInfo,
                             completionHandler: @escaping () -> Void) {
        completionHandler()
    }

    nonisolated func webView(_ webView: WKWebView,
                             runJavaScriptConfirmPanelWithMessage message: String,
                             initiatedByFrame frame: WKFrameInfo,
                             completionHandler: @escaping (Bool) -> Void) {
        completionHandler(true)
    }

    nonisolated func webView(_ webView: WKWebView,
                             runJavaScriptTextInputPanelWithPrompt prompt: String,
                             defaultText: String?,
                             initiatedByFrame frame: WKFrameInfo,
                             completionHandler: @escaping (String?) -> Void) {
        completionHandler(defaultText)
    }
}

import Foundation
import JavaScriptCore
import CryptoKit

// MARK: - JS 源引擎（JavaScriptCore，系统框架零依赖）
//
// 执行 CatVod / TVBox 风格 JS spider：
//   init(ext) / home(filter) / category(tid, pg, filter, extend) /
//   search(wd, quick, pg) / detail(ids) / play(flag, id, flags)
// 方法可同步返回 JSON 字符串/对象，也可返回 Promise，统一 await。
// spider 导出形态兼容：__jsEvalReturn()、module.exports、exports、
// 全局 spider 对象、全局同名函数；ESM 的 export default 做基础转译。
//
// 宿主桥（对齐 CatVod JS 生态常用面）：
//   req(url, options)        同步（返回 {code, content, headers}）与
//                            异步（options.complete 回调）两种形态
//   request(url, options)    同步返回 content 字符串（drpy 风格）
//   fetch(url, options)      Promise 形态基础子集
//   local.get/set/delete     按源隔离的持久化键值（支持 (key) 与 (ns, key)）
//   console.log / log / print
//   md5 / sha1 / sha256 / base64Encode / base64Decode / btoa / atob
//   sleep(ms) / setTimeout / clearTimeout / setInterval / clearInterval
//   URL / URLSearchParams / TextEncoder / TextDecoder 基础 polyfill
//
// 隔离与超时：每个源一个 JSContext + 串行队列，运行时按源缓存复用
// （脚本内容变化自动重建）；单次调用超时（默认 30s）返回错误不崩溃，
// JS 异常带堆栈进日志。注意 JavaScriptCore 无公开中断 API：超时后
// 底层 JS 仍在该源队列上跑完，后续调用排队等待——只影响该源。

/// JS 宿主桥的 HTTP 请求（可注入以便单测 mock）。
struct JSHTTPRequest {
    var url: String
    var method: String
    var headers: [String: String]
    var body: Data?
    var timeout: TimeInterval
}

struct JSHTTPResponse {
    var status: Int
    var headers: [String: String]
    var body: Data
}

typealias JSRequestHandler = (JSHTTPRequest) async throws -> JSHTTPResponse

/// 脚本源码 + 其 URL（相对 import 按此解析；合成脚本可为 nil）。
struct JSScriptSource {
    var code: String
    var baseURL: URL?
}

typealias JSScriptLoader = (SourceConfig) async throws -> JSScriptSource
/// ESM 依赖模块下载（可注入以便单测 mock）。
typealias JSModuleLoader = (URL) async throws -> String

final class JSEngine: SourceEngine {
    let kind: SourceKind = .quickJS

    private let scriptLoader: JSScriptLoader
    private let moduleLoader: JSModuleLoader
    private let requestHandler: JSRequestHandler
    private let callTimeout: TimeInterval
    private let localStoreDirectory: URL
    /// 默认远程加载器与 drpy 默认加载器可按 (config.id, api, ext) 直接走热运行时快路径，
    /// 避免每次请求重复读盘、拼接宿主、ESM 打包和算 MD5。单测注入自定义 loader 时关闭。
    private let cacheRuntimeByConfig: Bool
    private let maxRuntimes = 16
    private let runtimeTTL: TimeInterval = 6 * 3600

    private var runtimes: [UUID: JSRuntime] = [:]
    private let lock = NSLock()

    init(scriptLoader: JSScriptLoader? = nil,
         moduleLoader: JSModuleLoader? = nil,
         requestHandler: JSRequestHandler? = nil,
         callTimeout: TimeInterval = 30,
         localStoreDirectory: URL? = nil,
         cacheRuntimeByConfig: Bool? = nil) {
        self.cacheRuntimeByConfig = cacheRuntimeByConfig ?? (scriptLoader == nil)
        self.scriptLoader = scriptLoader ?? { config in
            try await JSScriptCache.shared.load(config: config)
        }
        self.moduleLoader = moduleLoader ?? { url in
            try await JSScriptCache.shared.loadModule(url: url)
        }
        self.requestHandler = requestHandler ?? { request in
            try await Self.defaultRequest(request)
        }
        self.callTimeout = callTimeout
        if let localStoreDirectory {
            self.localStoreDirectory = localStoreDirectory
        } else {
            let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
            self.localStoreDirectory = support
                .appendingPathComponent("MarcoMovie", isDirectory: true)
                .appendingPathComponent("jslocal", isDirectory: true)
        }
        try? FileManager.default.createDirectory(at: self.localStoreDirectory, withIntermediateDirectories: true)
    }

    // MARK: SourceEngine

    func home(config: SourceConfig) async throws -> (categories: [MediaCategory], items: [MediaItem]) {
        let json = try await call(config: config, method: "home", args: [true])
        // home(true) 的 filters 是源站筛选定义（安卓双通道远程侧）。
        SourceFilterDefinitionStore.shared.record(
            SourceFilterParser.parse(json: json), for: config)
        var result = try CmsParser.parseHome(data: Data(json.utf8))
        if result.items.isEmpty {
            // drpy2 / CatVodOpen 语义：home() 仅返回分类与筛选器，首页推荐条目在 homeVod()；
            // 未实现 homeVod 时静默返回空串，不刷异常日志。
            if let vodJSON = try? await call(config: config, method: "__mm_homeVod_opt", args: []),
               !vodJSON.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
               let vodItems = try? CmsParser.parseList(data: Data(vodJSON.utf8)),
               !vodItems.isEmpty {
                result = (result.categories, vodItems)
            }
        }
        AppLogger.shared.log("JS", "home 源=\(config.name) 分类=\(result.categories.count) 条目=\(result.items.count)")
        if result.categories.isEmpty && result.items.isEmpty {
            throw EngineError.emptyResult("JS 源「\(config.name)」首页没有返回分类和条目")
        }
        return result
    }

    var supportsRemoteFilter: Bool { true }

    func category(config: SourceConfig, categoryId: String, page: Int) async throws -> [MediaItem] {
        try await category(config: config, categoryId: categoryId,
                           page: page, extend: [:])
    }

    func category(config: SourceConfig, categoryId: String, page: Int,
                  extend: [String: String]) async throws -> [MediaItem] {
        let pg = max(page, 1)
        // spider category(tid, pg, filter, extend)：有筛选条件时
        // filter=true 并把 extend 字典原样传给源站（安卓同口径）。
        let json = try await call(config: config, method: "category",
                                  args: [categoryId, pg, !extend.isEmpty, extend])
        SourceFilterDefinitionStore.shared.record(
            SourceFilterParser.parse(json: json), for: config)
        let items = try CmsParser.parseList(data: Data(json.utf8))
        AppLogger.shared.log("JS", "category 源=\(config.name) tid=\(categoryId) pg=\(pg) extend=\(extend.keys.sorted()) 条目=\(items.count)")
        return items
    }

    func search(config: SourceConfig, keyword: String, page: Int) async throws -> [MediaItem] {
        let trimmed = keyword.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw EngineError.invalidConfig("搜索关键词为空")
        }
        let pg = max(page, 1)
        let quick = config.quickSearch ?? true
        let json = try await call(config: config, method: "search", args: [trimmed, quick, pg])
        let items = try CmsParser.parseList(data: Data(json.utf8))
        AppLogger.shared.log("JS", "search 源=\(config.name) wd=\(trimmed) pg=\(pg) 条目=\(items.count)")
        return items
    }

    func detail(config: SourceConfig, itemId: String) async throws -> MediaDetail {
        let json = try await call(config: config, method: "detail", args: [[itemId]])
        let detail = try CmsParser.parseDetail(data: Data(json.utf8))
        let episodeCount = detail.lines.reduce(0) { $0 + $1.episodes.count }
        AppLogger.shared.log("JS", "detail 源=\(config.name) ids=\(itemId) 线路=\(detail.lines.count) 分集=\(episodeCount)")
        return detail
    }

    func play(config: SourceConfig, episode: PlayEpisode) async throws -> PlayResult {
        let flag = episode.flag ?? ""
        let json = try await call(config: config, method: "play", args: [flag, episode.urlHint, [String]()])
        do {
            return try Self.parsePlayResult(json: json, config: config, episode: episode)
        } catch let sniff as PlaySniffNeeded {
            // parse=1 / jx=1：优先走订阅 parses 解析，再回落 WebView 嗅探（drpy 复用本引擎，同样受益）。
            AppLogger.shared.log("JS", "play parse/jx=1 转解析嗅探 源=\(config.name) jx=\(sniff.jx) page=\(sniff.url.prefix(120))")
            return try await PlayParseResolver.resolve(page: sniff, config: config)
        }
    }

    /// play 返回：{parse, url, header, format}。url 可能是字符串，
    /// 也可能是 [名称, 地址, 名称, 地址…] 交替数组（多清晰度），取第一个 http 地址。
    /// parse=1 且 url 不是媒体直链时抛 `PlaySniffNeeded`，由异步 play() 改走嗅探；
    /// parse=1 但 url 已是直链（部分 spider 误标）直接返回，不开 WebView。
    static func parsePlayResult(json: String, config: SourceConfig, episode: PlayEpisode) throws -> PlayResult {
        guard let data = json.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data) else {
            throw EngineError.parse("JS play 返回不是合法 JSON")
        }
        // 个别 spider 直接返回地址字符串。
        if let string = object as? String {
            return try makePlayResult(url: string, headers: config.headers, config: config, episode: episode)
        }
        guard let dict = object as? [String: Any] else {
            throw EngineError.parse("JS play 返回结构不符合预期")
        }
        var urlString: String? = nil
        if let string = dict["url"] as? String {
            urlString = string
        } else if let array = dict["url"] as? [Any] {
            urlString = array.compactMap { $0 as? String }
                .first { $0.hasPrefix("http://") || $0.hasPrefix("https://") }
        }
        guard let urlString, !urlString.isEmpty else {
            // 缺网盘 cookie 时 spider 常返回 {url:"", msg:"请先登录…"}，透传 msg 供弹窗扫码判定。
            let message = SubscriptionParser.stringValue(dict["msg"])
                ?? SubscriptionParser.stringValue(dict["message"]) ?? ""
            let signal = CloudLoginDetector.classify(message: message)
            if signal == .loginRequired || signal == .credentialExpired {
                throw EngineError.cloudLoginRequired(
                    provider: CloudLoginDetector.inferProvider(
                        message: message, urlHint: episode.urlHint,
                        lineName: nil, flag: episode.flag, proxyURL: nil),
                    message: message)
            }
            throw EngineError.emptyResult(
                message.isEmpty ? "JS 源「\(config.name)」play 没有返回播放地址" : message)
        }
        var headers = config.headers
        if let headerDict = dict["header"] as? [String: Any] {
            for (k, v) in headerDict {
                if let value = SubscriptionParser.stringValue(v) { headers[k] = value }
            }
        } else if let headerString = dict["header"] as? String,
                  let headerData = headerString.data(using: .utf8),
                  let headerDict = try? JSONSerialization.jsonObject(with: headerData) as? [String: Any] {
            for (k, v) in headerDict {
                if let value = SubscriptionParser.stringValue(v) { headers[k] = value }
            }
        }
        let danmaku = SubscriptionParser.stringValue(dict["danmaku"])
        let danmakuURL = (danmaku?.hasPrefix("http://") == true || danmaku?.hasPrefix("https://") == true) ? danmaku : nil
        // 同目录外挂字幕（TVBox subt），与 danmaku 同透传。
        let subtitleURL = SubtitleURLField.extract(
            from: dict, stringValue: SubscriptionParser.stringValue)
        let needsParse = (dict["parse"] as? NSNumber)?.intValue == 1
            || SubscriptionParser.stringValue(dict["parse"]) == "1"
        let needsJx = (dict["jx"] as? NSNumber)?.intValue == 1
            || SubscriptionParser.stringValue(dict["jx"]) == "1"
        if (needsParse || needsJx), !WebViewSniffLogic.isDirectMediaURL(urlString) {
            let flag = SubscriptionParser.stringValue(dict["flag"]) ?? episode.flag
            throw PlaySniffNeeded(url: urlString, headers: headers,
                                  danmakuURL: danmakuURL,
                                  subtitleURL: subtitleURL,
                                  jx: needsJx, flag: flag)
        }
        let format = SubscriptionParser.stringValue(dict["format"])
        var result = try makePlayResult(url: urlString, headers: headers, config: config, episode: episode)
        if let format { result.format = format }
        // 弹幕版 JS 源（danmaku.mjs）在 play 返回里带 danmaku 地址，透传播放器。
        if let danmakuURL {
            result.danmakuURL = danmakuURL
        }
        if let subtitleURL {
            result.subtitleURL = subtitleURL
        }
        return result
    }

    private static func makePlayResult(url: String,
                                       headers: [String: String],
                                       config: SourceConfig,
                                       episode: PlayEpisode) throws -> PlayResult {
        let trimmed = url.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix("http://") || trimmed.hasPrefix("https://"),
              URL(string: trimmed) != nil else {
            throw EngineError.invalidConfig("JS play 返回的不是 http 直链：\(trimmed.prefix(120))（可能需要解析/嗅探）")
        }
        let lower = trimmed.lowercased()
        let format: String? = lower.contains(".m3u8") ? "m3u8" : (lower.contains(".mp4") ? "mp4" : nil)
        AppLogger.shared.log("JS", "play 源=\(config.name) 集=\(episode.title) format=\(format ?? "未知")")
        return PlayResult(url: trimmed, headers: headers, format: format)
    }

    // MARK: 运行时管理

    private func call(config: SourceConfig, method: String, args: [Any]) async throws -> String {
        if config.isEngineReady == false {
            throw EngineError.notImplemented(kind: config.kind, integrationPath: "该源引擎待接入")
        }
        let ext = config.ext ?? ""
        if cacheRuntimeByConfig, let fast = fastReuseRuntime(for: config, ext: ext) {
            return try await fast.call(method: method, args: args, ext: ext, timeout: callTimeout)
        }
        let source = try await scriptLoader(config)
        // ESM 预处理：递归内联相对 import 依赖（JSC 不支持 import 语法）。
        let script = try await JSModuleBundler.bundle(source: source, loader: moduleLoader)
        let runtime = runtime(for: config, script: script)
        return try await runtime.call(method: method, args: args, ext: ext, timeout: callTimeout)
    }

    private func fastReuseRuntime(for config: SourceConfig, ext: String) -> JSRuntime? {
        lock.lock()
        defer { lock.unlock() }
        guard let existing = runtimes[config.id],
              existing.api == config.api,
              existing.ext == ext,
              Date().timeIntervalSince(existing.createdAt) < runtimeTTL else {
            return nil
        }
        existing.lastUsedAt = Date()
        return existing
    }

    private func runtime(for config: SourceConfig, script: String) -> JSRuntime {
        let hash = Self.md5Hex(script)
        lock.lock()
        if let existing = runtimes[config.id], existing.scriptHash == hash {
            existing.lastUsedAt = Date()
            lock.unlock()
            return existing
        }
        let runtime = JSRuntime(config: config,
                                script: script,
                                scriptHash: hash,
                                requestHandler: requestHandler,
                                localStoreDirectory: localStoreDirectory)
        var evicted: [JSRuntime] = []
        if let old = runtimes.updateValue(runtime, forKey: config.id) {
            evicted.append(old)
        }
        while runtimes.count > maxRuntimes {
            if let victimKey = runtimes
                .filter({ $0.key != config.id })
                .min(by: { $0.value.lastUsedAt < $1.value.lastUsedAt })?.key,
               let victim = runtimes.removeValue(forKey: victimKey) {
                evicted.append(victim)
            } else {
                break
            }
        }
        lock.unlock()
        for old in evicted { old.invalidate() }
        AppLogger.shared.log("JS", "创建运行时 源=\(config.name) scriptHash=\(hash.prefix(8))")
        return runtime
    }

    static func md5Hex(_ text: String) -> String {
        Insecure.MD5.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    private static func defaultRequest(_ request: JSHTTPRequest) async throws -> JSHTTPResponse {
        guard let url = URL(string: request.url) else {
            throw EngineError.invalidConfig("req 地址不合法：\(request.url)")
        }
        var urlRequest = URLRequest(url: url)
        urlRequest.httpMethod = request.method
        urlRequest.timeoutInterval = request.timeout
        for (k, v) in request.headers {
            urlRequest.setValue(v, forHTTPHeaderField: k)
        }
        urlRequest.httpBody = request.body
        let result = try await HTTPClient.shared.send(request: urlRequest)
        return JSHTTPResponse(status: result.status, headers: result.headers, body: result.data)
    }
}

// MARK: - 脚本缓存

/// 远程 JS 脚本缓存：Application Support/MarcoMovie/jscache/<md5(url)>.js，
/// TTL 6 小时；过期先尝试刷新，刷新失败用旧缓存（源站临时不可达不至于全挂）。
/// URL 带版本参数时缓存键随之变化，天然失效。
final class JSScriptCache {
    static let shared = JSScriptCache()
    private let directory: URL
    private let ttl: TimeInterval = 6 * 3600
    private let lock = NSLock()
    private var memoryCache: [String: (code: String, modifiedAt: Date)] = [:]
    private var inFlight: [String: Task<String, Error>] = [:]

    init(directory: URL? = nil) {
        if let directory {
            self.directory = directory
        } else {
            let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
            self.directory = support
                .appendingPathComponent("MarcoMovie", isDirectory: true)
                .appendingPathComponent("jscache", isDirectory: true)
        }
        try? FileManager.default.createDirectory(at: self.directory, withIntermediateDirectories: true)
    }

    /// 解析脚本地址：api 是 http(s) .js 用 api；否则 ext 是 http(s) .js 用 ext。
    static func scriptURL(for config: SourceConfig) -> String? {
        let api = config.api.trimmingCharacters(in: .whitespacesAndNewlines)
        if isScriptURL(api) { return api }
        if let ext = config.ext?.trimmingCharacters(in: .whitespacesAndNewlines),
           isScriptURL(ext) {
            return ext
        }
        return nil
    }

    private static func isScriptURL(_ value: String) -> Bool {
        guard value.hasPrefix("http://") || value.hasPrefix("https://") else { return false }
        let lower = value.lowercased()
        return SubscriptionParser.isJSScript(lower)
    }

    func load(config: SourceConfig) async throws -> JSScriptSource {
        guard let urlString = Self.scriptURL(for: config), let url = URL(string: urlString) else {
            throw EngineError.invalidConfig("JS 源「\(config.name)」的 api 不是脚本地址：\(config.api)")
        }
        let code = try await download(url: url, extraHeaders: config.headers, label: "源=\(config.name)")
        return JSScriptSource(code: code, baseURL: url)
    }

    /// ESM 依赖模块下载（与主脚本同一缓存）。
    func loadModule(url: URL) async throws -> String {
        try await download(url: url, extraHeaders: [:], label: "模块 \(url.lastPathComponent)")
    }

    private func download(url: URL, extraHeaders: [String: String], label: String) async throws -> String {
        let urlString = url.absoluteString
        enum Lookup {
            case hit(String)
            case task(Task<String, Error>, isOwner: Bool)
        }
        let lookup: Lookup = lock.withLock {
            if let mem = memoryCache[urlString], Date().timeIntervalSince(mem.modifiedAt) < ttl {
                return .hit(mem.code)
            }
            if let existingTask = inFlight[urlString] {
                return .task(existingTask, isOwner: false)
            }
            let task = Task<String, Error> { [directory, ttl] in
                let cacheFile = directory.appendingPathComponent("\(JSEngine.md5Hex(urlString)).js")
                let cached = try? String(contentsOf: cacheFile, encoding: .utf8)
                if let cached, let attrs = try? FileManager.default.attributesOfItem(atPath: cacheFile.path),
                   let modified = attrs[.modificationDate] as? Date,
                   Date().timeIntervalSince(modified) < ttl {
                    self.storeMemory(urlString: urlString, code: cached, modifiedAt: modified)
                    return cached
                }
                // 脚本托管（GitLab/GitHub 等）对非浏览器 UA 易 403：浏览器 UA + 同源 Referer。
                var headers = extraHeaders
                if headers["User-Agent"] == nil { headers["User-Agent"] = HTTPClient.browserUserAgent }
                if headers["Referer"] == nil, let scheme = url.scheme, let host = url.host {
                    headers["Referer"] = "\(scheme)://\(host)/"
                }
                do {
                    let script = try await HTTPClient.shared.getString(url: url, headers: headers)
                    guard !script.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                        throw EngineError.emptyResult("JS 脚本下载为空（\(SensitiveDataRedactor.displayHost(for: urlString))）")
                    }
                    let now = Date()
                    self.storeMemory(urlString: urlString, code: script, modifiedAt: now)
                    try? script.write(to: cacheFile, atomically: true, encoding: .utf8)
                    AppLogger.shared.log("JS", "脚本已下载并缓存 \(label) \(script.count) 字符")
                    return script
                } catch {
                    if let cached {
                        self.storeMemory(urlString: urlString, code: cached, modifiedAt: Date())
                        AppLogger.shared.log("JS", "脚本刷新失败，用旧缓存 \(label)：\(error.localizedDescription)")
                        return cached
                    }
                    throw EngineError.network("JS 脚本下载失败（\(label)）：\(error.localizedDescription)")
                }
            }
            inFlight[urlString] = task
            return .task(task, isOwner: true)
        }
        switch lookup {
        case .hit(let code):
            return code
        case .task(let task, let isOwner):
            defer {
                if isOwner {
                    lock.withLock { _ = inFlight.removeValue(forKey: urlString) }
                }
            }
            return try await task.value
        }
    }

    private func storeMemory(urlString: String, code: String, modifiedAt: Date) {
        lock.lock()
        defer { lock.unlock() }
        if memoryCache.count >= 64, let oldestKey = memoryCache.min(by: { $0.value.modifiedAt < $1.value.modifiedAt })?.key {
            memoryCache.removeValue(forKey: oldestKey)
        }
        memoryCache[urlString] = (code, modifiedAt)
    }
}

// MARK: - ESM 模块打包（import 内联）
//
// 真实 CatVod JS spider 普遍是 ESM：import { Crypto } from './lib/cat.js'、
// export default {...}、顶层 await。JavaScriptCore 不支持 import 语法，
// 直接 evaluate 会 SyntaxError（自测实证：全部 JS 站 Unexpected EOF）。
// 这里做够用的静态打包：
//   - 递归下载相对/绝对 URL 的 import 依赖（带去重与深度/数量上限），
//     每模块包进 IIFE，导出收集为对象，import 语句替换为绑定声明；
//   - 支持 import {a, b as c} / import def / import def, {a} /
//     import * as ns / import 'x' / export default / export 声明 /
//     export {a, b as c} / 再导出 export {a} from 'x'、export * as ns
//     from 'x'、export * from 'x'；行中形态（压缩单行脚本的
//     `;export{...}`、`}export{...}`）同样转译；
//   - 顶层 await 由运行时 async IIFE 包裹承接（见 JSRuntime）。
// 边界：不支持动态 import()、import 断言（with {type:...}）、
// 裸模块名（'crypto' 等非 URL 路径报错）、
// re-export 链的活绑定语义（值拷贝，spider 场景够用）、
// 字符串/注释里恰好写成合法 import/export 语句形态的可能误匹配
// （语句边界 + 合法形态双重约束降低概率）。
enum JSModuleBundler {

    // 语句边界：行首 / 分号 / 右花括号 / 换行。压缩单行脚本（cat.js 类依赖）
    // 的 import/export 出现在行中（`;export{...}`、`}export{...}`），
    // 只锚行首会漏转译 -> SyntaxError: Unexpected keyword 'export'。
    // 前置边界 + 后接合法形态双重约束，避免误伤对象键 export: / 动态
    // import() / import.meta；字符串/注释里恰好写成合法语句形态的仍可能
    // 误匹配（已知边界）。捕获组 1 恒为边界前缀，替换时原样保留。
    private static let boundary = #"(^|[;}\r\n])[ \t]*"#
    private static let identifier = #"[A-Za-z_$][\w$]*"#

    /// 组 2 = import 子句（副作用 import 时缺省），组 3 = 路径。
    private static let importRegex = try! NSRegularExpression(pattern:
        boundary + #"import[ \t]*(?:(\*[ \t]*as[ \t]+"# + identifier
        + #"|\{[^}]*\}|"# + identifier
        + #"(?:[ \t]*,[ \t]*(?:\{[^}]*\}|\*[ \t]*as[ \t]+"# + identifier
        + #"))?)[ \t]*from[ \t]*)?['"]([^'"]+)['"][ \t]*;?"#)

    /// export { a, b as c } from 'p'：组 2 = 名单，组 3 = 路径。
    private static let reexportListRegex = try! NSRegularExpression(pattern:
        boundary + #"export[ \t]*\{([^}]*)\}[ \t]*from[ \t]*['"]([^'"]+)['"][ \t]*;?"#)
    /// export * as ns from 'p'：组 2 = 名字，组 3 = 路径。
    private static let reexportStarAsRegex = try! NSRegularExpression(pattern:
        boundary + #"export[ \t]*\*[ \t]*as[ \t]+("# + identifier
        + #")[ \t]+from[ \t]*['"]([^'"]+)['"][ \t]*;?"#)
    /// export * from 'p'：组 2 = 路径。
    private static let reexportStarRegex = try! NSRegularExpression(pattern:
        boundary + #"export[ \t]*\*[ \t]*from[ \t]*['"]([^'"]+)['"][ \t]*;?"#)

    /// export { a, b as c };（不含 from，再导出已在 rewriteReExports 处理）：组 2 = 名单。
    private static let exportListRegex = try! NSRegularExpression(pattern:
        boundary + #"export[ \t]*\{([^}]*)\}(?![ \t]*from[ \t]*['"])[ \t]*;?"#)
    /// export default function/class NAME：组 2 = 缩进，组 3 = 声明，组 4 = 名字。
    private static let exportDefaultNamedRegex = try! NSRegularExpression(pattern:
        #"(^|[;}\r\n])([ \t]*)export[ \t]+default[ \t]+((?:async[ \t]+)?(?:function(?:[ \t]*\*[ \t]*|[ \t]+)|class[ \t]+)("#
        + identifier + #"))"#)
    /// export default <表达式>：组 2 = 缩进。
    private static let exportDefaultExprRegex = try! NSRegularExpression(pattern:
        #"(^|[;}\r\n])([ \t]*)export[ \t]+default(?=[ \t\r\n(\[{+\-!~'"`0-9A-Za-z_$])"#)
    /// export 声明：组 2 = 声明名。
    private static let exportDeclRegex = try! NSRegularExpression(pattern:
        boundary + #"export[ \t]+(?:async[ \t]+)?(?:function(?:[ \t]*\*[ \t]*|[ \t]+)|class[ \t]+|const[ \t]+|let[ \t]+|var[ \t]+)("#
        + identifier + #")"#)
    private static let exportStripRegex = try! NSRegularExpression(pattern:
        boundary + #"export[ \t]+(?=(?:async[ \t]+)?(?:function|class|const|let|var)\b)"#)

    static func bundle(source: JSScriptSource, loader: @escaping JSModuleLoader) async throws -> String {
        var state = State(loader: loader)
        let body = try await state.process(code: source.code, baseURL: source.baseURL, isEntry: true, depth: 0)
        return body
    }

    private struct State {
        let loader: JSModuleLoader
        var moduleVars: [String: String] = [:]   // URL -> 模块变量名（去重）
        var counter = 0
        var reexportCounter = 0

        mutating func process(code: String, baseURL: URL?, isEntry: Bool, depth: Int) async throws -> String {
            guard depth <= 8 else {
                throw EngineError.parse("JS import 嵌套过深（>8 层），疑似循环依赖")
            }
            // 快路径：非 ESM 脚本（如 drpy 规则脚本）直接跳过 9 轮全量正则扫描。
            let hasImportKeyword = code.contains("import")
            let hasExportKeyword = code.contains("export")
            if !hasImportKeyword && !hasExportKeyword {
                return isEntry ? code : (code + "\nreturn {};")
            }
            let rewritten = hasExportKeyword ? rewriteReExports(code) : (text: code, starVars: [])
            var text = rewritten.text
            // 逐个处理 import；用 UTF-16 偏移推进，消除 O(N^2) String.distance/index。
            if text.contains("import") {
                var scanUTF16 = 0
                while let match = firstMatch(JSModuleBundler.importRegex, in: text, fromUTF16: scanUTF16),
                      let fullRange = Range(match.range, in: text),
                      let pathRange = Range(match.range(at: 3), in: text) {
                    let prefix = Range(match.range(at: 1), in: text).map { String(text[$0]) } ?? ""
                    let clause = match.range(at: 2).location != NSNotFound
                        ? Range(match.range(at: 2), in: text).map { String(text[$0]) } : nil
                    let path = String(text[pathRange])
                    let matchUTF16Start = match.range.location
                    guard let resolved = resolve(path: path, baseURL: baseURL) else {
                        throw EngineError.parse("JS import 路径无法解析：\(path)（仅支持相对/绝对 URL）")
                    }
                    let replacement: String
                    if let existing = moduleVars[resolved.absoluteString] {
                        replacement = prefix + bindings(clause: clause, moduleVar: existing)
                    } else {
                        guard moduleVars.count < 32 else {
                            throw EngineError.parse("JS import 模块过多（>32），疑似异常脚本")
                        }
                        counter += 1
                        let moduleVar = "__mm_mod\(counter)"
                        moduleVars[resolved.absoluteString] = moduleVar
                        let depCode: String
                        do {
                            depCode = try await loader(resolved)
                        } catch {
                            throw EngineError.network("JS 依赖模块下载失败 \(resolved.absoluteString)：\(error.localizedDescription)")
                        }
                        let depBody = try await process(code: depCode, baseURL: resolved, isEntry: false, depth: depth + 1)
                        let wrapped = "var \(moduleVar) = (function() {\n\(depBody)\n})();\n"
                        replacement = prefix + wrapped + bindings(clause: clause, moduleVar: moduleVar)
                    }
                    text.replaceSubrange(fullRange, with: replacement)
                    scanUTF16 = matchUTF16Start + replacement.utf16.count
                }
            }
            return transformExports(text, isEntry: isEntry, starVars: rewritten.starVars)
        }

        private func firstMatch(_ regex: NSRegularExpression, in text: String, fromUTF16 offset: Int) -> NSTextCheckingResult? {
            let total = text.utf16.count
            guard offset <= total else { return nil }
            return regex.firstMatch(in: text, range: NSRange(location: offset, length: total - offset))
        }

        /// 再导出改写为 import + export 列表，复用 import 内联与导出收集；
        /// export * 无静态名单，记录星变量名，transformExports 时运行时合并。
        private mutating func rewriteReExports(_ code: String) -> (text: String, starVars: [String]) {
            var text = code
            var starVars: [String] = []
            guard text.contains("from") else { return (text, starVars) }

            // export { a, b as c, default as d } from 'p'
            var scanUTF16 = 0
            while let match = firstMatch(JSModuleBundler.reexportListRegex, in: text, fromUTF16: scanUTF16),
                  let full = Range(match.range, in: text),
                  let inner = Range(match.range(at: 2), in: text),
                  let pathRange = Range(match.range(at: 3), in: text) {
                let matchUTF16Start = match.range.location
                guard let items = parseNameList(String(text[inner])), !items.isEmpty else {
                    scanUTF16 = matchUTF16Start + max(1, match.range.length)
                    continue
                }
                let prefix = Range(match.range(at: 1), in: text).map { String(text[$0]) } ?? ""
                let path = String(text[pathRange])
                var importItems: [String] = []
                var exportItems: [String] = []
                for item in items {
                    reexportCounter += 1
                    let temp = "__mm_reexport\(reexportCounter)"
                    importItems.append("\(item.local) as \(temp)")
                    exportItems.append("\(temp) as \(item.name)")
                }
                let replacement = prefix
                    + "import {\(importItems.joined(separator: ", "))} from '\(path)';"
                    + "export {\(exportItems.joined(separator: ", "))};"
                text.replaceSubrange(full, with: replacement)
                scanUTF16 = matchUTF16Start + replacement.utf16.count
            }

            // export * as ns from 'p'
            scanUTF16 = 0
            while let match = firstMatch(JSModuleBundler.reexportStarAsRegex, in: text, fromUTF16: scanUTF16),
                  let full = Range(match.range, in: text),
                  let nameRange = Range(match.range(at: 2), in: text),
                  let pathRange = Range(match.range(at: 3), in: text) {
                let matchUTF16Start = match.range.location
                let prefix = Range(match.range(at: 1), in: text).map { String(text[$0]) } ?? ""
                reexportCounter += 1
                let temp = "__mm_reexport\(reexportCounter)"
                let replacement = prefix
                    + "import * as \(temp) from '\(String(text[pathRange]))';"
                    + "export {\(temp) as \(String(text[nameRange]))};"
                text.replaceSubrange(full, with: replacement)
                scanUTF16 = matchUTF16Start + replacement.utf16.count
            }

            // export * from 'p'
            scanUTF16 = 0
            while let match = firstMatch(JSModuleBundler.reexportStarRegex, in: text, fromUTF16: scanUTF16),
                  let full = Range(match.range, in: text),
                  let pathRange = Range(match.range(at: 2), in: text) {
                let matchUTF16Start = match.range.location
                let prefix = Range(match.range(at: 1), in: text).map { String(text[$0]) } ?? ""
                reexportCounter += 1
                let temp = "__mm_star\(reexportCounter)"
                starVars.append(temp)
                let replacement = prefix + "import * as \(temp) from '\(String(text[pathRange]))';"
                text.replaceSubrange(full, with: replacement)
                scanUTF16 = matchUTF16Start + replacement.utf16.count
            }

            return (text, starVars)
        }

        private func resolve(path: String, baseURL: URL?) -> URL? {
            if path.hasPrefix("http://") || path.hasPrefix("https://") {
                return URL(string: path)
            }
            guard path.hasPrefix("./") || path.hasPrefix("../") || path.hasPrefix("/"),
                  let baseURL else { return nil }
            return URL(string: path, relativeTo: baseURL)?.absoluteURL
        }

        /// 解析花括号名单：a, b as c。非法形态返回 nil（调用方不转译）。
        private func parseNameList(_ inner: String) -> [(local: String, name: String)]? {
            var result: [(local: String, name: String)] = []
            for rawItem in inner.split(separator: ",", omittingEmptySubsequences: false) {
                let tokens = rawItem.split(whereSeparator: { $0.isWhitespace }).map(String.init)
                if tokens.isEmpty { continue }   // 空列表 / 尾随逗号
                if tokens.count == 1, isIdentifier(tokens[0]) {
                    result.append((tokens[0], tokens[0]))
                } else if tokens.count == 3, tokens[1] == "as",
                          isIdentifier(tokens[0]), isIdentifier(tokens[2]) {
                    result.append((tokens[0], tokens[2]))
                } else {
                    return nil
                }
            }
            return result
        }

        private func isIdentifier(_ value: String) -> Bool {
            guard let first = value.first,
                  first.isLetter || first == "_" || first == "$" else { return false }
            return value.allSatisfy { $0.isLetter || $0.isNumber || $0 == "_" || $0 == "$" }
        }

        /// import 子句 -> 绑定声明。
        private func bindings(clause: String?, moduleVar: String) -> String {
            guard let clause else { return "" }   // 副作用 import
            var result: [String] = []
            var rest = clause.trimmingCharacters(in: .whitespacesAndNewlines)
            if let braceStart = rest.firstIndex(of: "{"),
               let braceEnd = rest.lastIndex(of: "}") {
                let inner = String(rest[rest.index(after: braceStart)..<braceEnd])
                for item in parseNameList(inner) ?? [] {
                    result.append("var \(item.name) = \(moduleVar).\(item.local);")
                }
                rest = (String(rest[..<braceStart]) + String(rest[rest.index(after: braceEnd)...]))
                    .trimmingCharacters(in: CharacterSet(charactersIn: " ,\t\r\n"))
            }
            // rest 余下：空 / 默认名 / * as ns / 默认名, * as ns
            for part in rest.split(separator: ",") {
                let tokens = part.split(whereSeparator: { $0.isWhitespace }).map(String.init)
                if tokens.count == 3, tokens[0] == "*", tokens[1] == "as", isIdentifier(tokens[2]) {
                    result.append("var \(tokens[2]) = \(moduleVar);")
                } else if tokens.count == 1, isIdentifier(tokens[0]) {
                    result.append("var \(tokens[0]) = \(moduleVar).default;")
                }
            }
            return result.joined(separator: "\n")
        }

        /// export 形态转译。入口：export default / export {…} -> module.exports；
        /// 依赖模块：收集导出并在末尾 return 导出对象（export * 运行时合并）。
        private func transformExports(_ code: String, isEntry: Bool, starVars: [String]) -> String {
            if !code.contains("export") && starVars.isEmpty {
                return isEntry ? code : (code + "\nreturn {};")
            }
            var text = code
            var exported: [(local: String, name: String)] = []

            // export { a, b as c };
            var scanUTF16 = 0
            while let match = firstMatch(JSModuleBundler.exportListRegex, in: text, fromUTF16: scanUTF16),
                  let full = Range(match.range, in: text),
                  let inner = Range(match.range(at: 2), in: text) {
                let matchUTF16Start = match.range.location
                guard let items = parseNameList(String(text[inner])) else {
                    scanUTF16 = matchUTF16Start + max(1, match.range.length)
                    continue
                }
                let prefix = Range(match.range(at: 1), in: text).map { String(text[$0]) } ?? ""
                exported.append(contentsOf: items)
                let replacement: String
                if isEntry, starVars.isEmpty, !items.isEmpty {
                    let pairs = items.map { "\($0.name): \($0.local)" }.joined(separator: ", ")
                    replacement = prefix + "module.exports = {\(pairs)};"
                } else {
                    // 依赖模块只收集、末尾统一 return；入口有 export * 时末尾合并赋值。
                    replacement = prefix
                }
                text.replaceSubrange(full, with: replacement)
                scanUTF16 = matchUTF16Start + replacement.utf16.count
            }

            // export default function/class NAME -> 保留声明，记默认导出名
            let fullRange = NSRange(text.startIndex..<text.endIndex, in: text)
            if let match = JSModuleBundler.exportDefaultNamedRegex.firstMatch(in: text, range: fullRange),
               let full = Range(match.range, in: text),
               let declRange = Range(match.range(at: 3), in: text),
               let nameRange = Range(match.range(at: 4), in: text) {
                let prefix = Range(match.range(at: 1), in: text).map { String(text[$0]) } ?? ""
                let indent = Range(match.range(at: 2), in: text).map { String(text[$0]) } ?? ""
                let name = String(text[nameRange])
                text.replaceSubrange(full, with: prefix + indent + String(text[declRange]))
                if isEntry {
                    text += "\nmodule.exports = \(name);"
                } else {
                    exported.append((name, "default"))
                }
            } else if let match = JSModuleBundler.exportDefaultExprRegex.firstMatch(in: text, range: fullRange),
                      let full = Range(match.range, in: text) {
                // export default <表达式>（含匿名 function/class）
                let prefix = Range(match.range(at: 1), in: text).map { String(text[$0]) } ?? ""
                let indent = Range(match.range(at: 2), in: text).map { String(text[$0]) } ?? ""
                if isEntry {
                    text.replaceSubrange(full, with: prefix + indent + "module.exports =")
                } else {
                    text.replaceSubrange(full, with: prefix + indent + "var __mm_default =")
                    exported.append(("__mm_default", "default"))
                }
            }

            // export 声明 -> 去前缀并收集名字（多声明符只收集首个，spider 场景够用）
            JSModuleBundler.exportDeclRegex.enumerateMatches(
                in: text, range: NSRange(text.startIndex..<text.endIndex, in: text)) { match, _, _ in
                if let match, let range = Range(match.range(at: 2), in: text) {
                    let name = String(text[range])
                    exported.append((name, name))
                }
            }
            text = JSModuleBundler.exportStripRegex.stringByReplacingMatches(
                in: text, range: NSRange(text.startIndex..<text.endIndex, in: text),
                withTemplate: "$1")

            let pairs = exported.map { "\($0.name): \($0.local)" }.joined(separator: ", ")
            if !starVars.isEmpty {
                // export * 合并：不含 default，显式导出优先。入口同时有
                // export default 时会被此赋值覆盖——spider 入口极少如此，已知边界。
                let merge = "(function() { var __mm_o = {}; [\(starVars.joined(separator: ", "))]"
                    + ".forEach(function(__mm_m) { Object.keys(__mm_m).forEach(function(__mm_k) {"
                    + " if (__mm_k !== 'default') { __mm_o[__mm_k] = __mm_m[__mm_k]; } }); });"
                    + " return Object.assign(__mm_o, {\(pairs)}); })()"
                text += isEntry ? "\nmodule.exports = \(merge);" : "\nreturn \(merge);"
            } else if !isEntry {
                text += "\nreturn {\(pairs)};"
            }
            return text
        }
    }
}

// MARK: - JS 运行时（单源一个 JSContext，串行队列）

private final class JSRuntime {
    let scriptHash: String
    let api: String
    let ext: String
    let createdAt = Date()
    var lastUsedAt = Date()
    private let config: SourceConfig
    private let script: String
    private let requestHandler: JSRequestHandler
    private let localFile: URL
    private let queue = DispatchQueue(label: "app.marcomovie.js-runtime", qos: .userInitiated)
    private let localSaveQueue = DispatchQueue(label: "app.marcomovie.js-local-save", qos: .utility)
    private static let localMemLock = NSLock()
    private static var localMemCache: [String: [String: String]] = [:]

    private var context: JSContext?
    private var contextReady = false
    private var preparing = false
    private var readyWaiters: [(Result<Void, Error>) -> Void] = []
    private var readyDeadlineWork: DispatchWorkItem?
    private var initialized = false
    private var localValues: [String: String] = [:]
    private var localSaveWork: DispatchWorkItem?
    /// pending/callTimeouts/cancelledCallIds 由 pendingLock 保护：
    /// 超时 resume 必须移出 JS queue——queue 被同步 req/死循环
    /// 占住时，排进 queue 的超时永远轮不到，调用方无限挂起。
    private let pendingLock = NSLock()
    private var pending: [String: CheckedContinuation<String, Error>] = [:]
    private var callTimeouts: [String: DispatchWorkItem] = [:]
    private var cancelledCallIds: Set<String> = []

    /// 原子认领 pending continuation（超时/取消/完成三方竞速，
    /// 只有认领成功者 resume，防 double-resume 崩溃）。
    private func claimPending(_ callId: String)
        -> CheckedContinuation<String, Error>? {
        pendingLock.withLock {
            callTimeouts.removeValue(forKey: callId)?.cancel()
            return pending.removeValue(forKey: callId)
        }
    }

    private func hasPending(_ callId: String) -> Bool {
        pendingLock.withLock { pending[callId] != nil }
    }
    private var timers: [String: DispatchWorkItem] = [:]
    private var lastException: String?
    private let syncTaskLock = NSLock()
    private var activeSyncTask: Task<Void, Never>?

    init(config: SourceConfig,
         script: String,
         scriptHash: String,
         requestHandler: @escaping JSRequestHandler,
         localStoreDirectory: URL) {
        self.config = config
        self.api = config.api
        self.ext = config.ext ?? ""
        self.script = script
        self.scriptHash = scriptHash
        self.requestHandler = requestHandler
        self.localFile = localStoreDirectory.appendingPathComponent("\(config.id.uuidString).json")
        let cached: [String: String]? = Self.localMemLock.withLock {
            Self.localMemCache[localFile.path]
        }
        if let cached {
            localValues = cached
        } else if let data = try? Data(contentsOf: localFile),
                  let dict = try? JSONSerialization.jsonObject(with: data) as? [String: String] {
            localValues = dict
            Self.localMemLock.withLock { Self.localMemCache[localFile.path] = dict }
        }
    }

    func invalidate() {
        syncTaskLock.lock()
        activeSyncTask?.cancel()
        activeSyncTask = nil
        syncTaskLock.unlock()
        queue.async { [weak self] in
            guard let self else { return }
            self.readyDeadlineWork?.cancel()
            self.readyDeadlineWork = nil
            for (_, t) in self.timers { t.cancel() }
            self.timers.removeAll()
            self.pendingLock.withLock {
                for (_, w) in self.callTimeouts { w.cancel() }
                self.callTimeouts.removeAll()
            }
        }
    }

    /// 调用 spider 方法，返回结果 JSON 字符串。支持 Task 取消立即返回与超时兜底。
    func call(method: String, args: [Any], ext: String, timeout: TimeInterval) async throws -> String {
        let callId = UUID().uuidString
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                queue.async { [weak self] in
                    guard let self else {
                        continuation.resume(throwing: EngineError.parse("JS 运行时已释放"))
                        return
                    }
                    let wasCancelled = self.pendingLock.withLock {
                        self.cancelledCallIds.remove(callId) != nil
                    }
                    if wasCancelled || Task.isCancelled {
                        continuation.resume(throwing: CancellationError())
                        return
                    }
                    // 超时兜底：JS 无中断 API，超时只放弃等待，底层
                    // 继续跑完。resume 在 global 队列直接执行，绝不
                    // 排进可能被同步 req/死循环占死的 JS queue。
                    let timer = DispatchWorkItem { [weak self] in
                        guard let self,
                              let pending = self.claimPending(callId)
                        else { return }
                        AppLogger.shared.log("JS", "调用超时 源=\(self.config.name) method=\(method) timeout=\(Int(timeout))s")
                        pending.resume(throwing: EngineError.network("JS 源「\(self.config.name)」\(method) 调用超时（\(Int(timeout))s）"))
                    }
                    let cancelledDuringSetup = self.pendingLock.withLock {
                        if self.cancelledCallIds.remove(callId) != nil {
                            return true
                        }
                        self.pending[callId] = continuation
                        self.callTimeouts[callId] = timer
                        return false
                    }
                    if cancelledDuringSetup {
                        continuation.resume(throwing: CancellationError())
                        return
                    }
                    DispatchQueue.global().asyncAfter(deadline: .now() + timeout, execute: timer)

                    self.prepareContext { [weak self] prepareResult in
                        guard let self else { return }
                        guard self.hasPending(callId) else { return }
                        if case .failure(let error) = prepareResult {
                            self.finish(callId: callId, result: .failure(error))
                            return
                        }
                        if !self.initialized {
                            self.invoke(method: "__mm_init", args: [ext], callId: callId + "-init") { [weak self] result in
                                guard let self else { return }
                                switch result {
                                case .success:
                                    self.initialized = true
                                    self.invoke(method: method, args: args, callId: callId) { [weak self] result in
                                        self?.finish(callId: callId, result: result)
                                    }
                                case .failure(let error):
                                    self.finish(callId: callId, result: .failure(error))
                                }
                            }
                        } else {
                            self.invoke(method: method, args: args, callId: callId) { [weak self] result in
                                self?.finish(callId: callId, result: result)
                            }
                        }
                    }
                }
            }
        } onCancel: { [weak self] in
            guard let self else { return }
            // 取消同样移出 JS queue：queue 卡死时取消也要立即生效。
            if let cont = self.claimPending(callId) {
                cont.resume(throwing: CancellationError())
                let empty = self.pendingLock.withLock { self.pending.isEmpty }
                if empty {
                    self.syncTaskLock.lock()
                    self.activeSyncTask?.cancel()
                    self.syncTaskLock.unlock()
                }
            } else {
                self.pendingLock.withLock {
                    _ = self.cancelledCallIds.insert(callId)
                }
            }
        }
    }

    private func finish(callId: String, result: Result<String, Error>) {
        // finish 在 queue 上调用，但认领走锁：与超时/取消竞速时
        // 只有一方拿到 continuation，另一方静默丢弃。
        guard let continuation = claimPending(callId) else { return }
        continuation.resume(with: result)
    }

    /// 在 queue 上经 JS 侧 __mm_call 调用，Promise 完成时回调（仍在 queue）。
    private var invokeCallbacks: [String: (Result<String, Error>) -> Void] = [:]

    private func invoke(method: String,
                        args: [Any],
                        callId: String,
                        completion: @escaping (Result<String, Error>) -> Void) {
        guard let context else {
            completion(.failure(EngineError.parse("JS 上下文未创建")))
            return
        }
        invokeCallbacks[callId] = completion
        let argsJSON: String
        if let data = try? JSONSerialization.data(withJSONObject: args),
           let text = String(data: data, encoding: .utf8) {
            argsJSON = text
        } else {
            argsJSON = "[]"
        }
        lastException = nil
        _ = context.objectForKeyedSubscript("__mm_call")?
            .call(withArguments: [method, argsJSON, callId])
        if let exception = lastException {
            invokeCallbacks.removeValue(forKey: callId)
            AppLogger.shared.log("JS", "调用异常 源=\(config.name) method=\(method)：\(exception)")
            completion(.failure(EngineError.parse("JS 源「\(config.name)」\(method) 异常：\(exception)")))
        }
    }

    // MARK: 上下文创建与宿主桥

    /// 创建上下文、注入宿主桥、加载脚本。脚本包进 async IIFE：
    /// 承接顶层 await；spider 解析在 IIFE 内完成，__mm_ready 置位后回调。
    /// 必须在 queue 上调用；回调也在 queue 上。
    private func prepareContext(completion: @escaping (Result<Void, Error>) -> Void) {
        if context != nil && contextReady {
            completion(.success(()))
            return
        }
        readyWaiters.append(completion)
        if preparing { return }
        preparing = true

        guard let ctx = JSContext() else {
            finishPrepare(.failure(EngineError.parse("无法创建 JavaScriptCore 上下文")))
            return
        }
        ctx.name = "MarcoMovie-\(config.name)"
        ctx.exceptionHandler = { [weak self] _, exception in
            let message = exception?.toString() ?? "未知 JS 异常"
            let stackValue = exception?.objectForKeyedSubscript("stack")
            let stack = (stackValue?.isUndefined == false && stackValue?.isNull == false)
                ? stackValue?.toString() : nil
            self?.lastException = stack.map { "\(message)\n\($0)" } ?? message
        }
        installBridge(ctx)

        lastException = nil
        _ = ctx.evaluateScript(Self.prelude, withSourceURL: URL(string: "marcomovie://js-prelude.js"))
        if let exception = lastException {
            finishPrepare(.failure(EngineError.parse("JS 宿主桥初始化失败：\(exception)")))
            return
        }
        context = ctx
        lastException = nil
        _ = ctx.evaluateScript(Self.wrapScript(script),
                               withSourceURL: URL(string: "marcomovie://spider-\(config.id.uuidString).js"))
        if let exception = lastException {
            // 同步抛出的多为 SyntaxError（打包后仍有不支持语法）。
            context = nil
            AppLogger.shared.log("JS", "脚本加载异常 源=\(config.name)：\(exception)")
            finishPrepare(.failure(EngineError.parse(
                "JS 源「\(config.name)」脚本加载失败：\(exception)；\(Self.scriptDigest(script))")))
            return
        }
        // 大多数无顶层 await 的脚本在 evaluateScript 结束时已同步完成，直接 0ms 返回，避免 50ms 轮询。
        if checkReadyState() { return }
        let deadlineWork = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.queue.async {
                guard self.preparing else { return }
                self.context = nil
                self.finishPrepare(.failure(EngineError.network(
                    "JS 源「\(self.config.name)」脚本加载超时（顶层 await 未完成）；\(Self.scriptDigest(self.script))")))
            }
        }
        readyDeadlineWork = deadlineWork
        DispatchQueue.global().asyncAfter(deadline: .now() + 30, execute: deadlineWork)
    }

    @discardableResult
    private func checkReadyState() -> Bool {
        guard let ctx = context else { return false }
        if ctx.objectForKeyedSubscript("__mm_ready")?.toBool() == true {
            contextReady = true
            AppLogger.shared.log("JS", "运行时就绪 源=\(config.name)")
            finishPrepare(.success(()))
            return true
        }
        let loadError = ctx.objectForKeyedSubscript("__mm_loadError")
        if let loadError, !loadError.isNull, !loadError.isUndefined {
            let message = loadError.toString() ?? "未知错误"
            context = nil
            AppLogger.shared.log("JS", "脚本加载异常 源=\(config.name)：\(message)")
            finishPrepare(.failure(EngineError.parse(
                "JS 源「\(config.name)」脚本加载失败：\(message)；\(Self.scriptDigest(script))")))
            return true
        }
        return false
    }

    private func finishPrepare(_ result: Result<Void, Error>) {
        preparing = false
        readyDeadlineWork?.cancel()
        readyDeadlineWork = nil
        let waiters = readyWaiters
        readyWaiters.removeAll()
        for waiter in waiters {
            waiter(result)
        }
    }

    /// 脚本摘要：长度 + 首尾各 200 字符（压平空白），供加载失败判读。
    private static func scriptDigest(_ script: String) -> String {
        func flat(_ text: Substring) -> String {
            text.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
        }
        return "脚本 \(script.count) 字符，首：\(flat(script.prefix(200))) … 尾：\(flat(script.suffix(200)))"
    }

    /// async IIFE 包裹：顶层 await 可用；把 spider 相关全局提升到 globalThis
    /// 供 __mm_resolveSpider 识别（IIFE 内声明不自动成为全局）。
    private static func wrapScript(_ script: String) -> String {
        """
        globalThis.__mm_ready = false;
        globalThis.__mm_loadError = null;
        (async function() {
          try {
        \(script)
            ;['init', 'home', 'category', 'search', 'detail', 'play', 'rule', 'spider', '__jsEvalReturn']
              .forEach(function(name) {
                try {
                  var value = eval(name);
                  if (value !== undefined && typeof globalThis[name] === 'undefined') {
                    globalThis[name] = value;
                  }
                } catch (e) {}
              });
            __mm_resolveSpider();
            globalThis.__mm_ready = true;
          } catch (error) {
            globalThis.__mm_loadError =
              String((error && error.message || error) + '\\n' + (error && error.stack || ''));
          } finally {
            if (typeof __mm_notifyReady === 'function') { __mm_notifyReady(); }
          }
        })();
        """
    }

    private func installBridge(_ ctx: JSContext) {
        let notifyReadyBlock: @convention(block) () -> Void = { [weak self] in
            guard let self else { return }
            self.queue.async { [weak self] in
                guard let self, self.preparing else { return }
                _ = self.checkReadyState()
            }
        }
        ctx.setObject(notifyReadyBlock, forKeyedSubscript: "__mm_notifyReady" as NSString)

        let logBlock: @convention(block) (String, String) -> Void = { [weak self] level, message in
            AppLogger.shared.log("JS-\(self?.config.name ?? "?")", "[\(level)] \(message)")
        }
        ctx.setObject(logBlock, forKeyedSubscript: "__mm_log" as NSString)

        let doneBlock: @convention(block) (String, String) -> Void = { [weak self] callId, json in
            guard let self else { return }
            self.queue.async {
                self.invokeCallbacks.removeValue(forKey: callId)?(.success(json))
            }
        }
        ctx.setObject(doneBlock, forKeyedSubscript: "__mm_done" as NSString)

        let failBlock: @convention(block) (String, String) -> Void = { [weak self] callId, message in
            guard let self else { return }
            self.queue.async {
                AppLogger.shared.log("JS", "spider 异常 源=\(self.config.name)：\(message)")
                self.invokeCallbacks.removeValue(forKey: callId)?(
                    .failure(EngineError.parse("JS 源「\(self.config.name)」执行异常：\(message)")))
            }
        }
        ctx.setObject(failBlock, forKeyedSubscript: "__mm_fail" as NSString)

        let reqSyncBlock: @convention(block) (String) -> String = { [weak self] requestJSON in
            guard let self else { return Self.responseJSON(status: 0, headers: [:], body: "") }
            return self.performRequestSync(requestJSON: requestJSON)
        }
        ctx.setObject(reqSyncBlock, forKeyedSubscript: "__mm_reqSync" as NSString)

        let reqAsyncBlock: @convention(block) (String, String) -> Void = { [weak self] requestJSON, callbackId in
            guard let self else { return }
            Task.detached { [weak self] in
                guard let self else { return }
                let response = await self.performRequest(requestJSON: requestJSON)
                self.queue.async { [weak self] in
                    guard let self, let ctx = self.context else { return }
                    _ = ctx.objectForKeyedSubscript("__mm_reqComplete")?
                        .call(withArguments: [callbackId, response])
                }
            }
        }
        ctx.setObject(reqAsyncBlock, forKeyedSubscript: "__mm_reqAsync" as NSString)

        let localGetBlock: @convention(block) (String) -> String = { [weak self] key in
            guard let self else { return "null" }
            let value = self.localValues[key]
            return Self.jsonString(value as Any? ?? NSNull())
        }
        ctx.setObject(localGetBlock, forKeyedSubscript: "__mm_localGet" as NSString)

        let localSetBlock: @convention(block) (String, String) -> Void = { [weak self] key, value in
            guard let self else { return }
            self.localValues[key] = value
            self.saveLocal()
        }
        ctx.setObject(localSetBlock, forKeyedSubscript: "__mm_localSet" as NSString)

        let localDeleteBlock: @convention(block) (String) -> Void = { [weak self] key in
            guard let self else { return }
            self.localValues.removeValue(forKey: key)
            self.saveLocal()
        }
        ctx.setObject(localDeleteBlock, forKeyedSubscript: "__mm_localDelete" as NSString)

        let hashBlock: @convention(block) (String, String) -> String = { algo, text in
            let data = Data(text.utf8)
            switch algo.lowercased() {
            case "md5":
                return Insecure.MD5.hash(data: data).map { String(format: "%02x", $0) }.joined()
            case "sha1":
                return Insecure.SHA1.hash(data: data).map { String(format: "%02x", $0) }.joined()
            default:
                return SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
            }
        }
        ctx.setObject(hashBlock, forKeyedSubscript: "__mm_hash" as NSString)

        let b64EncodeBlock: @convention(block) (String) -> String = { text in
            Data(text.utf8).base64EncodedString()
        }
        ctx.setObject(b64EncodeBlock, forKeyedSubscript: "__mm_b64encode" as NSString)

        let b64DecodeBlock: @convention(block) (String) -> String = { text in
            guard let data = Data(base64Encoded: text) else { return "" }
            return String(decoding: data, as: UTF8.self)
        }
        ctx.setObject(b64DecodeBlock, forKeyedSubscript: "__mm_b64decode" as NSString)

        let sleepBlock: @convention(block) (Double) -> Void = { ms in
            Thread.sleep(forTimeInterval: min(max(ms, 0), 10_000) / 1000)
        }
        ctx.setObject(sleepBlock, forKeyedSubscript: "__mm_sleep" as NSString)

        let setTimerBlock: @convention(block) (String, Double, Bool) -> Void = { [weak self] timerId, ms, repeats in
            guard let self else { return }
            self.scheduleTimer(id: timerId, ms: ms, repeats: repeats)
        }
        ctx.setObject(setTimerBlock, forKeyedSubscript: "__mm_setTimer" as NSString)

        let clearTimerBlock: @convention(block) (String) -> Void = { [weak self] timerId in
            guard let self else { return }
            self.queue.async { [weak self] in
                self?.timers.removeValue(forKey: timerId)?.cancel()
            }
        }
        ctx.setObject(clearTimerBlock, forKeyedSubscript: "__mm_clearTimer" as NSString)
    }

    private func scheduleTimer(id: String, ms: Double, repeats: Bool) {
        // 在 JS queue 上调用（桥函数执行于 queue）。
        timers[id]?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.queue.async { [weak self] in
                guard let self, let ctx = self.context else { return }
                _ = ctx.objectForKeyedSubscript("__mm_timerFire")?.call(withArguments: [id])
                if repeats {
                    self.scheduleTimer(id: id, ms: ms, repeats: true)
                } else {
                    self.timers.removeValue(forKey: id)
                }
            }
        }
        timers[id] = work
        DispatchQueue.global().asyncAfter(deadline: .now() + max(ms, 0) / 1000, execute: work)
    }

    private func saveLocal() {
        let snapshot = localValues
        let file = localFile
        Self.localMemLock.withLock {
            Self.localMemCache[file.path] = snapshot
        }
        localSaveQueue.async { [weak self] in
            guard let self else { return }
            self.localSaveWork?.cancel()
            let work = DispatchWorkItem {
                if let data = try? JSONSerialization.data(withJSONObject: snapshot) {
                    try? data.write(to: file, options: .atomic)
                }
            }
            self.localSaveWork = work
            self.localSaveQueue.asyncAfter(deadline: .now() + 0.25, execute: work)
        }
    }

    // MARK: req 执行

    private func performRequestSync(requestJSON: String) -> String {
        let semaphore = DispatchSemaphore(value: 0)
        var result = Self.responseJSON(status: 0, headers: [:], body: "")
        let task = Task.detached(priority: .userInitiated) { [weak self] in
            if let self {
                result = await self.performRequest(requestJSON: requestJSON)
            }
            semaphore.signal()
        }
        syncTaskLock.lock()
        activeSyncTask = task
        syncTaskLock.unlock()
        // 同步 req 阻塞 JS queue 等网络；超时由请求自身 timeout 兜底，再加 5s 宽限。
        let timeout = Self.requestTimeout(requestJSON: requestJSON) + 5
        let waitResult = semaphore.wait(timeout: .now() + timeout)
        syncTaskLock.lock()
        if activeSyncTask == task { activeSyncTask = nil }
        syncTaskLock.unlock()
        if waitResult == .timedOut {
            task.cancel()
            AppLogger.shared.log("JS", "同步 req 等待超时 源=\(config.name)")
            return Self.responseJSON(status: 0, headers: [:], body: "")
        }
        return result
    }

    private func performRequest(requestJSON: String) async -> String {
        guard let data = requestJSON.data(using: .utf8),
              let dict = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let url = dict["url"] as? String else {
            return Self.responseJSON(status: 0, headers: [:], body: "")
        }
        let method = (dict["method"] as? String) ?? "GET"
        var headers: [String: String] = [:]
        if let headerDict = dict["headers"] as? [String: Any] {
            for (k, v) in headerDict {
                if let value = SubscriptionParser.stringValue(v) { headers[k] = value }
            }
        }
        var body: Data? = nil
        if let bodyString = dict["data"] as? String, !bodyString.isEmpty {
            body = Data(bodyString.utf8)
        }
        let timeout = Self.requestTimeout(requestJSON: requestJSON)
        let request = JSHTTPRequest(url: url, method: method, headers: headers, body: body, timeout: timeout)
        do {
            let response = try await requestHandler(request)
            let text = String(decoding: response.body, as: UTF8.self)
            return Self.responseJSON(status: response.status, headers: response.headers, body: text)
        } catch {
            AppLogger.shared.log("JS", "req 失败 源=\(config.name) url=\(url)：\(error.localizedDescription)")
            return Self.responseJSON(status: 0, headers: [:], body: "")
        }
    }

    private static func requestTimeout(requestJSON: String) -> TimeInterval {
        guard let data = requestJSON.data(using: .utf8),
              let dict = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let ms = (dict["timeout"] as? NSNumber)?.doubleValue, ms > 0 else {
            return 20
        }
        // CatVod options.timeout 单位为毫秒；个别脚本传秒，做量级兼容。
        return ms > 1000 ? ms / 1000 : ms
    }

    private static func responseJSON(status: Int, headers: [String: String], body: String) -> String {
        jsonString(["code": status, "content": body, "headers": headers])
    }

    private static func jsonString(_ value: Any) -> String {
        // 顶层片段（字符串/数字/null）包一层数组再剥掉，兼容各 iOS 版本。
        guard let data = try? JSONSerialization.data(withJSONObject: [value]),
              let text = String(data: data, encoding: .utf8),
              text.hasPrefix("["), text.hasSuffix("]") else {
            return "null"
        }
        return String(text.dropFirst().dropLast())
    }

    // MARK: JS prelude（宿主桥 JS 侧）

    private static let prelude = """
    var module = { exports: {} };
    var exports = module.exports;
    var global = globalThis;
    var __mm_reqCallbacks = {};
    var __mm_timers = {};
    var __mm_timerSeq = 0;
    var __mm_spider = null;

    function __mm_stringify(v) {
      if (v === undefined) return 'undefined';
      if (typeof v === 'string') return v;
      try { return JSON.stringify(v); } catch (e) { return String(v); }
    }
    var console = {
      log: function() { __mm_log('log', Array.prototype.map.call(arguments, __mm_stringify).join(' ')); },
      info: function() { __mm_log('info', Array.prototype.map.call(arguments, __mm_stringify).join(' ')); },
      warn: function() { __mm_log('warn', Array.prototype.map.call(arguments, __mm_stringify).join(' ')); },
      error: function() { __mm_log('error', Array.prototype.map.call(arguments, __mm_stringify).join(' ')); },
      debug: function() { __mm_log('debug', Array.prototype.map.call(arguments, __mm_stringify).join(' ')); }
    };
    function log() { console.log.apply(null, arguments); }
    function print() { console.log.apply(null, arguments); }

    function __mm_normalizeReq(url, options) {
      options = options || {};
      var headers = options.headers || options.header || {};
      var data = options.data !== undefined ? options.data : options.body;
      if (data !== undefined && data !== null && typeof data === 'object') {
        var ct = '';
        for (var k in headers) { if (k.toLowerCase() === 'content-type') ct = headers[k]; }
        if (ct.indexOf('application/json') >= 0) {
          data = JSON.stringify(data);
        } else {
          var parts = [];
          for (var key in data) {
            parts.push(encodeURIComponent(key) + '=' + encodeURIComponent(data[key]));
          }
          data = parts.join('&');
          if (!ct) headers['Content-Type'] = 'application/x-www-form-urlencoded';
        }
      }
      return {
        url: String(url),
        method: (options.method || (data ? 'POST' : 'GET')).toUpperCase(),
        headers: headers,
        data: data === undefined || data === null ? '' : String(data),
        timeout: options.timeout || 20000
      };
    }
    function req(url, options) {
      if (typeof options === 'function') options = { complete: options };
      options = options || {};
      var request = __mm_normalizeReq(url, options);
      if (typeof options.complete === 'function') {
        var id = 'req' + (++__mm_timerSeq);
        __mm_reqCallbacks[id] = options.complete;
        __mm_reqAsync(JSON.stringify(request), id);
        return undefined;
      }
      return JSON.parse(__mm_reqSync(JSON.stringify(request)));
    }
    function __mm_reqComplete(id, responseJSON) {
      var cb = __mm_reqCallbacks[id];
      delete __mm_reqCallbacks[id];
      if (cb) cb(JSON.parse(responseJSON));
    }
    function request(url, options) {
      var res = req(url, options);
      return res ? (res.content || '') : '';
    }
    function fetch(url, options) {
      options = options || {};
      return new Promise(function(resolve) {
        var opt = {};
        for (var k in options) opt[k] = options[k];
        opt.complete = function(res) {
          resolve({
            status: res.code,
            ok: res.code >= 200 && res.code < 300,
            headers: { get: function(name) {
              var hs = res.headers || {};
              for (var h in hs) { if (h.toLowerCase() === String(name).toLowerCase()) return hs[h]; }
              return null;
            } },
            text: function() { return Promise.resolve(res.content || ''); },
            json: function() { return Promise.resolve(JSON.parse(res.content || 'null')); }
          });
        };
        req(url, opt);
      });
    }

    var local = {
      get: function(a, b) {
        var key = b === undefined ? String(a) : String(a) + ':' + String(b);
        return JSON.parse(__mm_localGet(key));
      },
      set: function(a, b, c) {
        if (c === undefined) { __mm_localSet(String(a), String(b)); }
        else { __mm_localSet(String(a) + ':' + String(b), String(c)); }
      },
      delete: function(a, b) {
        var key = b === undefined ? String(a) : String(a) + ':' + String(b);
        __mm_localDelete(key);
      }
    };

    function md5(text) { return __mm_hash('md5', String(text)); }
    function sha1(text) { return __mm_hash('sha1', String(text)); }
    function sha256(text) { return __mm_hash('sha256', String(text)); }
    function base64Encode(text) { return __mm_b64encode(String(text)); }
    function base64Decode(text) { return __mm_b64decode(String(text)); }
    function btoa(text) { return __mm_b64encode(String(text)); }
    function atob(text) { return __mm_b64decode(String(text)); }
    function sleep(ms) { __mm_sleep(Number(ms) || 0); }
    function joinUrl(base, url) {
      url = String(url == null ? '' : url).trim();
      base = String(base == null ? '' : base).trim();
      if (!url) return base;
      if (/^https?:\\/\\//i.test(url)) return url;
      if (url.indexOf('//') === 0) {
        var sm = base.match(/^https?:/i);
        return (sm ? sm[0] : 'https:') + url;
      }
      var m = base.match(/^(https?:\\/\\/[^\\/]+)(\\/[^?#]*)?/i);
      if (!m) return url;
      if (url.charAt(0) === '/') return m[1] + url;
      var path = m[2] || '/';
      var dir = path.slice(0, path.lastIndexOf('/') + 1);
      var parts = (dir + url).split('/');
      var out = [];
      for (var i = 0; i < parts.length; i++) {
        if (parts[i] === '..') { if (out.length > 1) out.pop(); }
        else if (parts[i] !== '.') out.push(parts[i]);
      }
      return m[1] + out.join('/');
    }

    function setTimeout(fn, ms) {
      var id = 't' + (++__mm_timerSeq);
      __mm_timers[id] = fn;
      __mm_setTimer(id, Number(ms) || 0, false);
      return id;
    }
    function setInterval(fn, ms) {
      var id = 't' + (++__mm_timerSeq);
      __mm_timers[id] = fn;
      __mm_setTimer(id, Number(ms) || 0, true);
      return id;
    }
    function clearTimeout(id) { delete __mm_timers[id]; __mm_clearTimer(String(id)); }
    function clearInterval(id) { clearTimeout(id); }
    function __mm_timerFire(id) {
      var fn = __mm_timers[id];
      if (typeof fn === 'function') {
        try { fn(); } catch (e) { console.error('timer error: ' + (e && e.stack || e)); }
      }
    }

    if (typeof URLSearchParams === 'undefined') {
      globalThis.URLSearchParams = function(init) {
        this._map = {};
        if (typeof init === 'string') {
          var s = init.charAt(0) === '?' ? init.slice(1) : init;
          s.split('&').forEach(function(pair) {
            if (!pair) return;
            var i = pair.indexOf('=');
            var k = i >= 0 ? pair.slice(0, i) : pair;
            var v = i >= 0 ? pair.slice(i + 1) : '';
            this._map[decodeURIComponent(k)] = decodeURIComponent(v.replace(/\\+/g, ' '));
          }, this);
        } else if (init && typeof init === 'object') {
          for (var k in init) this._map[k] = String(init[k]);
        }
      };
      URLSearchParams.prototype.get = function(k) {
        return Object.prototype.hasOwnProperty.call(this._map, k) ? this._map[k] : null;
      };
      URLSearchParams.prototype.set = function(k, v) { this._map[k] = String(v); };
      URLSearchParams.prototype.has = function(k) {
        return Object.prototype.hasOwnProperty.call(this._map, k);
      };
      URLSearchParams.prototype.toString = function() {
        var parts = [];
        for (var k in this._map) parts.push(encodeURIComponent(k) + '=' + encodeURIComponent(this._map[k]));
        return parts.join('&');
      };
    }
    if (typeof URL === 'undefined') {
      globalThis.URL = function(url, base) {
        var href = String(url);
        if (base && !/^[a-z][a-z0-9+.-]*:/i.test(href)) {
          var b = String(base);
          if (href.charAt(0) === '/') {
            var m = b.match(/^([a-z][a-z0-9+.-]*:\\/\\/[^\\/]+)/i);
            href = (m ? m[1] : '') + href;
          } else {
            href = b.replace(/[^\\/]*$/, '') + href;
          }
        }
        this.href = href;
        var m2 = href.match(/^([a-z][a-z0-9+.-]*:)\\/\\/([^\\/?#]*)([^?#]*)(\\?[^#]*)?(#.*)?$/i);
        this.protocol = m2 ? m2[1] : '';
        this.host = m2 ? m2[2] : '';
        this.hostname = this.host.split(':')[0];
        this.pathname = m2 && m2[3] ? m2[3] : '/';
        this.search = m2 && m2[4] ? m2[4] : '';
        this.hash = m2 && m2[5] ? m2[5] : '';
        this.origin = this.protocol + '//' + this.host;
        this.searchParams = new URLSearchParams(this.search);
      };
      URL.prototype.toString = function() { return this.href; };
    }
    if (typeof TextEncoder === 'undefined') {
      globalThis.TextEncoder = function() {};
      TextEncoder.prototype.encode = function(text) {
        var utf8 = unescape(encodeURIComponent(String(text)));
        var bytes = new Uint8Array(utf8.length);
        for (var i = 0; i < utf8.length; i++) bytes[i] = utf8.charCodeAt(i);
        return bytes;
      };
      globalThis.TextDecoder = function() {};
      TextDecoder.prototype.decode = function(bytes) {
        var s = '';
        for (var i = 0; i < bytes.length; i++) s += String.fromCharCode(bytes[i]);
        return decodeURIComponent(escape(s));
      };
    }

    // pdfh/pdfa/pd：CatVod 宿主桥 HTML 提取（规则以 && 分段，末段为 Text/Html/属性名提取，
    // 前段为 jsoup/cheerio 风格选择器链）。JavaScriptCore 无 DOMParser，此为纯 JS 迷你解析器。
    var __mm_voidTags = { area: 1, base: 1, br: 1, col: 1, embed: 1, hr: 1, img: 1, input: 1, link: 1, meta: 1, param: 1, source: 1, track: 1, wbr: 1 };
    var __mm_rawTags = { script: 1, style: 1 };
    var __mm_rcdataTags = { textarea: 1, title: 1 };
    var __mm_blockTags = { address: 1, article: 1, aside: 1, blockquote: 1, dd: 1, div: 1, dl: 1, dt: 1, fieldset: 1, figcaption: 1, figure: 1, footer: 1, form: 1, h1: 1, h2: 1, h3: 1, h4: 1, h5: 1, h6: 1, header: 1, hr: 1, li: 1, main: 1, nav: 1, ol: 1, p: 1, pre: 1, section: 1, table: 1, td: 1, th: 1, tr: 1, ul: 1 };
    // 末段若是已知标签名则按选择器处理（取外层 HTML）；title/style 等同名属性优先按属性提取，故不在此列。
    var __mm_knownTags = { a: 1, abbr: 1, address: 1, article: 1, aside: 1, audio: 1, b: 1, blockquote: 1, body: 1, br: 1, button: 1, canvas: 1, caption: 1, code: 1, col: 1, colgroup: 1, datalist: 1, dd: 1, del: 1, details: 1, dfn: 1, dialog: 1, div: 1, dl: 1, dt: 1, em: 1, fieldset: 1, figcaption: 1, figure: 1, footer: 1, form: 1, h1: 1, h2: 1, h3: 1, h4: 1, h5: 1, h6: 1, head: 1, header: 1, hr: 1, html: 1, i: 1, iframe: 1, img: 1, input: 1, ins: 1, kbd: 1, label: 1, legend: 1, li: 1, link: 1, main: 1, map: 1, mark: 1, menu: 1, meta: 1, meter: 1, nav: 1, noscript: 1, object: 1, ol: 1, optgroup: 1, option: 1, output: 1, p: 1, picture: 1, pre: 1, progress: 1, q: 1, s: 1, samp: 1, script: 1, section: 1, select: 1, small: 1, source: 1, span: 1, strong: 1, sub: 1, summary: 1, sup: 1, svg: 1, table: 1, tbody: 1, td: 1, template: 1, textarea: 1, tfoot: 1, th: 1, thead: 1, time: 1, tr: 1, track: 1, u: 1, ul: 1, var: 1, video: 1, wbr: 1 };
    var __mm_entities = { amp: '&', lt: '<', gt: '>', quot: '"', apos: "'" };
    var __mm_entityCodes = { nbsp: 160, iexcl: 161, cent: 162, pound: 163, curren: 164, yen: 165, brvbar: 166, sect: 167, uml: 168, copy: 169, ordf: 170, laquo: 171, not: 172, shy: 173, reg: 174, macr: 175, deg: 176, plusmn: 177, sup2: 178, sup3: 179, acute: 180, micro: 181, para: 182, middot: 183, cedil: 184, sup1: 185, ordm: 186, raquo: 187, frac14: 188, frac12: 189, frac34: 190, iquest: 191, times: 215, divide: 247, hellip: 8230, ndash: 8211, mdash: 8212, lsquo: 8216, rsquo: 8217, sbquo: 8218, ldquo: 8220, rdquo: 8221, bdquo: 8222, dagger: 8224, Dagger: 8225, bull: 8226, permil: 8240, prime: 8242, Prime: 8243, lsaquo: 8249, rsaquo: 8250, oline: 8254, frasl: 8260, euro: 8364, trade: 8482, larr: 8592, uarr: 8593, rarr: 8594, darr: 8595, harr: 8596, minus: 8722, lowast: 8727, radic: 8730, infin: 8734, cap: 8745, cup: 8746, ne: 8800, equiv: 8801, le: 8804, ge: 8805, spades: 9824, clubs: 9827, hearts: 9829, diams: 9830 };
    for (var __mm_ek in __mm_entityCodes) {
      __mm_entities[__mm_ek] = String.fromCharCode(__mm_entityCodes[__mm_ek]);
    }

    function __mm_decodeEntities(s) {
      if (s.indexOf('&') < 0) return s;
      return s.replace(/&(#x[0-9a-fA-F]+|#[0-9]+|[a-zA-Z][a-zA-Z0-9]*);/g, function(m, body) {
        if (body.charAt(0) === '#') {
          var code = (body.charAt(1) === 'x' || body.charAt(1) === 'X')
            ? parseInt(body.slice(2), 16) : parseInt(body.slice(1), 10);
          if (isNaN(code) || code <= 0) return m;
          if (code > 0xFFFF && String.fromCodePoint) return String.fromCodePoint(code);
          return String.fromCharCode(code);
        }
        var v = __mm_entities[body] !== undefined ? __mm_entities[body] : __mm_entities[body.toLowerCase()];
        return v === undefined ? m : v;
      });
    }

    var __mm_impliedClose = {
      li: { li: 1 },
      dt: { dt: 1, dd: 1 },
      dd: { dt: 1, dd: 1 },
      tr: { tr: 1, td: 1, th: 1 },
      td: { td: 1, th: 1 },
      th: { td: 1, th: 1 },
      thead: { thead: 1, tbody: 1, tfoot: 1, tr: 1, td: 1, th: 1 },
      tbody: { thead: 1, tbody: 1, tfoot: 1, tr: 1, td: 1, th: 1 },
      tfoot: { thead: 1, tbody: 1, tfoot: 1, tr: 1, td: 1, th: 1 },
      option: { option: 1 },
      optgroup: { option: 1, optgroup: 1 },
      a: { a: 1 },
      button: { button: 1 }
    };

    var __mm_domCache = [];
    function __mm_isWS(c) { return c === 32 || c === 9 || c === 10 || c === 13 || c === 12; }
    function __mm_isAlpha(c) { return (c >= 65 && c <= 90) || (c >= 97 && c <= 122); }

    function __mm_parseHtml(html) {
      if (html) {
        for (var ci = 0; ci < __mm_domCache.length; ci++) {
          if (__mm_domCache[ci].html === html) {
            var hit = __mm_domCache[ci];
            if (ci > 0) {
              __mm_domCache.splice(ci, 1);
              __mm_domCache.unshift(hit);
            }
            return hit.root;
          }
        }
      }
      var root = { tag: '#root', attrs: {}, children: [], parent: null, _idx: 0 };
      var stack = [root];
      var seq = 1;
      var i = 0;
      var n = html.length;
      var lower = null;
      function top() { return stack[stack.length - 1]; }
      function addText(text, raw) {
        if (!text) return;
        top().children.push({ tag: '#text', text: raw ? text : __mm_decodeEntities(text),
                              attrs: {}, children: [], parent: top(), _idx: seq++ });
      }
      while (i < n) {
        var lt = html.indexOf('<', i);
        if (lt < 0) { addText(html.slice(i)); break; }
        if (lt > i) addText(html.slice(i, lt));
        var c1 = html.charAt(lt + 1);
        if (c1 === '!') {
          if (html.slice(lt, lt + 4) === '<!--') {
            var endC = html.indexOf('-->', lt + 4);
            i = endC < 0 ? n : endC + 3;
          } else if (html.slice(lt, lt + 9) === '<![CDATA[') {
            var endD = html.indexOf(']]>', lt + 9);
            addText(endD < 0 ? html.slice(lt + 9) : html.slice(lt + 9, endD), true);
            i = endD < 0 ? n : endD + 3;
          } else {
            var endB = html.indexOf('>', lt + 2);
            i = endB < 0 ? n : endB + 1;
          }
          continue;
        }
        if (c1 === '?') {
          var endQ = html.indexOf('>', lt + 2);
          i = endQ < 0 ? n : endQ + 1;
          continue;
        }
        if (c1 === '/') {
          var endE = html.indexOf('>', lt + 2);
          if (endE < 0) { i = n; break; }
          var nameE = html.slice(lt + 2, endE).trim().split(/\\s+/)[0].toLowerCase();
          for (var s = stack.length - 1; s > 0; s--) {
            if (stack[s].tag === nameE) { stack.length = s; break; }
          }
          i = endE + 1;
          continue;
        }
        if (!__mm_isAlpha(html.charCodeAt(lt + 1))) { addText('<'); i = lt + 1; continue; }
        var j = lt + 1;
        while (j < n) {
          var cc = html.charCodeAt(j);
          if (__mm_isWS(cc) || cc === 47 || cc === 62) break;
          j++;
        }
        var tag = html.slice(lt + 1, j).toLowerCase();
        var attrs = {};
        var selfClose = false;
        while (j < n) {
          while (j < n && __mm_isWS(html.charCodeAt(j))) j++;
          if (j >= n) break;
          var chCode = html.charCodeAt(j);
          if (chCode === 62) { j++; break; }
          if (chCode === 47) {
            if (html.charCodeAt(j + 1) === 62) { selfClose = true; j += 2; break; }
            j++;
            continue;
          }
          var aStart = j;
          while (j < n) {
            var ac = html.charCodeAt(j);
            if (__mm_isWS(ac) || ac === 61 || ac === 47 || ac === 62) break;
            j++;
          }
          var aName = html.slice(aStart, j).toLowerCase();
          while (j < n && __mm_isWS(html.charCodeAt(j))) j++;
          var aVal = '';
          if (html.charCodeAt(j) === 61) {
            j++;
            while (j < n && __mm_isWS(html.charCodeAt(j))) j++;
            var q = html.charAt(j);
            if (q === '"' || q === "'") {
              var qEnd = html.indexOf(q, j + 1);
              if (qEnd < 0) { aVal = html.slice(j + 1); j = n; }
              else { aVal = html.slice(j + 1, qEnd); j = qEnd + 1; }
            } else {
              var vStart = j;
              while (j < n) {
                var vc = html.charCodeAt(j);
                if (__mm_isWS(vc) || vc === 62) break;
                j++;
              }
              aVal = html.slice(vStart, j);
            }
          }
          if (aName && attrs[aName] === undefined) attrs[aName] = __mm_decodeEntities(aVal);
        }
        // 隐含闭合：<li> 未闭合又来 <li>、块级元素闭合 <p> 等。
        var closers = __mm_impliedClose[tag];
        while (stack.length > 1) {
          var t = stack[stack.length - 1].tag;
          if (closers && closers[t]) { stack.pop(); continue; }
          if (t === 'p' && (__mm_blockTags[tag] || tag === 'p')) { stack.pop(); continue; }
          if (t === 'head' && tag === 'body') { stack.pop(); continue; }
          break;
        }
        var el = { tag: tag, attrs: attrs, children: [], parent: top(), _idx: seq++ };
        top().children.push(el);
        i = j;
        if (selfClose || __mm_voidTags[tag]) continue;
        if (__mm_rawTags[tag] || __mm_rcdataTags[tag]) {
          if (!lower) lower = html.toLowerCase();
          var idx = lower.indexOf('</' + tag, i);
          var content = idx < 0 ? html.slice(i) : html.slice(i, idx);
          if (content) {
            el.children.push({ tag: '#text',
                               text: __mm_rcdataTags[tag] ? __mm_decodeEntities(content) : content,
                               attrs: {}, children: [], parent: el, _idx: seq++ });
          }
          if (idx < 0) { i = n; }
          else {
            var gt = html.indexOf('>', idx);
            i = gt < 0 ? n : gt + 1;
          }
          continue;
        }
        stack.push(el);
      }
      if (html && html.length >= 64) {
        __mm_domCache.unshift({ html: html, root: root });
        if (__mm_domCache.length > 6) __mm_domCache.pop();
      }
      return root;
    }

    function __mm_escapeText(s) {
      return s.replace(/&/g, '&amp;').replace(/</g, '&lt;').replace(/>/g, '&gt;');
    }
    function __mm_escapeAttr(s) {
      return __mm_escapeText(s).replace(/"/g, '&quot;');
    }
    function __mm_innerHtml(el) {
      var parts = [];
      for (var i = 0; i < el.children.length; i++) {
        var c = el.children[i];
        if (c.tag === '#text') parts.push(__mm_rawTags[el.tag] ? c.text : __mm_escapeText(c.text));
        else parts.push(__mm_outerHtml(c));
      }
      return parts.join('');
    }
    function __mm_outerHtml(el) {
      if (el.tag === '#text') return __mm_escapeText(el.text);
      if (el.tag === '#root') return __mm_innerHtml(el);
      var out = '<' + el.tag;
      for (var k in el.attrs) out += ' ' + k + '="' + __mm_escapeAttr(el.attrs[k]) + '"';
      out += '>';
      if (__mm_voidTags[el.tag]) return out;
      return out + __mm_innerHtml(el) + '</' + el.tag + '>';
    }

    function __mm_textOf(el, ownOnly) {
      var parts = [];
      function walk(node, isRoot) {
        if (node.tag === '#text') { parts.push(node.text); return; }
        if (!isRoot && __mm_rawTags[node.tag]) return;
        var block = __mm_blockTags[node.tag] || node.tag === 'br';
        if (block && !isRoot) parts.push(' ');
        for (var i = 0; i < node.children.length; i++) {
          var c = node.children[i];
          if (ownOnly && c.tag !== '#text') continue;
          walk(c, false);
        }
        if (block && !isRoot) parts.push(' ');
      }
      walk(el, true);
      return parts.join('').replace(/[\\s\\u00a0\\u3000]+/g, ' ').trim();
    }

    function __mm_splitTopLevel(s, sep) {
      var parts = [], buf = '', depthB = 0, depthP = 0, quote = '';
      for (var i = 0; i < s.length; i++) {
        var ch = s.charAt(i);
        if (quote) { buf += ch; if (ch === quote) quote = ''; continue; }
        if (ch === '"' || ch === "'") { quote = ch; buf += ch; continue; }
        if (ch === '[') depthB++;
        else if (ch === ']') depthB--;
        else if (ch === '(') depthP++;
        else if (ch === ')') depthP--;
        if (ch === sep && depthB === 0 && depthP === 0) { parts.push(buf); buf = ''; continue; }
        buf += ch;
      }
      parts.push(buf);
      return parts;
    }

    var __mm_stepsCache = {};
    var __mm_stepsCacheCount = 0;
    function __mm_splitSelectorSteps(sel) {
      if (__mm_stepsCache[sel]) return __mm_stepsCache[sel];
      var steps = [], buf = '', combinator = null, depthB = 0, depthP = 0, quote = '';
      function flush(nextComb) {
        var compound = buf.trim();
        if (compound) steps.push({ combinator: combinator || ' ', compound: compound });
        buf = '';
        combinator = nextComb;
      }
      for (var i = 0; i < sel.length; i++) {
        var ch = sel.charAt(i);
        if (quote) { buf += ch; if (ch === quote) quote = ''; continue; }
        if (ch === '"' || ch === "'") { quote = ch; buf += ch; continue; }
        if (ch === '[') depthB++;
        else if (ch === ']') depthB--;
        else if (ch === '(') depthP++;
        else if (ch === ')') depthP--;
        if (depthB === 0 && depthP === 0) {
          if (ch === '>' || ch === '+' || ch === '~') { flush(ch); continue; }
          if (__mm_isWS(sel.charCodeAt(i))) {
            var k = i + 1;
            while (k < sel.length && __mm_isWS(sel.charCodeAt(k))) k++;
            var nx = sel.charAt(k);
            if (buf.trim() && nx && nx !== '>' && nx !== '+' && nx !== '~') flush(' ');
            continue;
          }
        }
        buf += ch;
      }
      flush(null);
      if (__mm_stepsCacheCount >= 256) { __mm_stepsCache = {}; __mm_stepsCacheCount = 0; }
      __mm_stepsCache[sel] = steps;
      __mm_stepsCacheCount++;
      return steps;
    }

    function __mm_parseAttrSelector(inner) {
      var m = inner.match(/^\\s*([^\\s~|^$*!=\\]]+)\\s*(?:([~|^$*!]?=)\\s*(?:"([^"]*)"|'([^']*)'|([^\\s\\]]+?))\\s*([iIsS])?)?\\s*$/);
      if (!m) return { type: 'attr', name: inner.trim().toLowerCase(), op: null, value: '', ci: false };
      var value = m[3] !== undefined ? m[3] : (m[4] !== undefined ? m[4] : (m[5] || ''));
      return { type: 'attr', name: m[1].toLowerCase(), op: m[2] || null, value: value,
               ci: !!(m[6] && (m[6] === 'i' || m[6] === 'I')) };
    }

    var __mm_compoundCache = {};
    var __mm_compoundCacheCount = 0;
    function __mm_parseCompound(compound) {
      if (__mm_compoundCache[compound]) return __mm_compoundCache[compound];
      var simples = [], i = 0, n = compound.length;
      while (i < n) {
        var ch = compound.charAt(i);
        if (ch === '*') { simples.push({ type: 'tag', value: '*' }); i++; continue; }
        if (ch === '.' || ch === '#') {
          var j = i + 1;
          while (j < n && !/[\\s.#\\[\\]:>+~*,()]/.test(compound.charAt(j))) j++;
          simples.push({ type: ch === '.' ? 'class' : 'id', value: compound.slice(i + 1, j) });
          i = j;
          continue;
        }
        if (ch === '[') {
          var end = i + 1, q = '';
          while (end < n) {
            var c = compound.charAt(end);
            if (q) { if (c === q) q = ''; }
            else if (c === '"' || c === "'") q = c;
            else if (c === ']') break;
            end++;
          }
          simples.push(__mm_parseAttrSelector(compound.slice(i + 1, end)));
          i = end + 1;
          continue;
        }
        if (ch === ':') {
          var j2 = i + 1;
          while (j2 < n && /[a-zA-Z-]/.test(compound.charAt(j2))) j2++;
          var name = compound.slice(i + 1, j2).toLowerCase();
          var arg = null;
          if (compound.charAt(j2) === '(') {
            var depth = 1, k = j2 + 1, q2 = '';
            while (k < n && depth > 0) {
              var c2 = compound.charAt(k);
              if (q2) { if (c2 === q2) q2 = ''; }
              else if (c2 === '"' || c2 === "'") q2 = c2;
              else if (c2 === '(') depth++;
              else if (c2 === ')') depth--;
              k++;
            }
            arg = compound.slice(j2 + 1, k - 1);
            i = k;
          } else {
            i = j2;
          }
          simples.push({ type: 'pseudo', name: name, arg: arg });
          continue;
        }
        var j3 = i;
        while (j3 < n && /[a-zA-Z0-9_-]/.test(compound.charAt(j3))) j3++;
        if (j3 === i) { i++; continue; }
        simples.push({ type: 'tag', value: compound.slice(i, j3).toLowerCase() });
        i = j3;
      }
      if (__mm_compoundCacheCount >= 256) { __mm_compoundCache = {}; __mm_compoundCacheCount = 0; }
      __mm_compoundCache[compound] = simples;
      __mm_compoundCacheCount++;
      return simples;
    }

    function __mm_elementChildren(el) {
      return el.children.filter(function(c) { return c.tag !== '#text'; });
    }
    function __mm_siblingIndex(el, ofType) {
      if (!el.parent) return 1;
      var sibs = __mm_elementChildren(el.parent);
      var idx = 0;
      for (var i = 0; i < sibs.length; i++) {
        if (ofType && sibs[i].tag !== el.tag) continue;
        idx++;
        if (sibs[i] === el) return idx;
      }
      return idx;
    }
    function __mm_siblingCount(el, ofType) {
      if (!el.parent) return 1;
      var sibs = __mm_elementChildren(el.parent);
      if (!ofType) return sibs.length;
      return sibs.filter(function(s) { return s.tag === el.tag; }).length;
    }
    function __mm_nthMatches(index, arg) {
      var a = String(arg || '').replace(/\\s+/g, '').toLowerCase();
      var coef, offset;
      if (a === 'odd') { coef = 2; offset = 1; }
      else if (a === 'even') { coef = 2; offset = 0; }
      else {
        var m = a.match(/^([+-]?\\d*)n([+-]\\d+)?$/);
        if (m) {
          coef = (m[1] === '' || m[1] === '+') ? 1 : (m[1] === '-' ? -1 : parseInt(m[1], 10));
          offset = m[2] ? parseInt(m[2], 10) : 0;
        } else {
          coef = 0;
          offset = parseInt(a, 10);
          if (isNaN(offset)) return false;
        }
      }
      if (coef === 0) return index === offset;
      var diff = index - offset;
      return diff % coef === 0 && diff / coef >= 0;
    }
    function __mm_unquote(s) {
      var v = String(s || '').trim();
      if (v.length >= 2 && ((v.charAt(0) === '"' && v.charAt(v.length - 1) === '"')
          || (v.charAt(0) === "'" && v.charAt(v.length - 1) === "'"))) {
        return v.slice(1, -1);
      }
      return v;
    }

    function __mm_matches(el, simples) {
      for (var i = 0; i < simples.length; i++) {
        var s = simples[i];
        if (s.type === 'tag') {
          if (s.value !== '*' && el.tag !== s.value) return false;
        } else if (s.type === 'class') {
          var cls = el._clsList;
          if (cls === undefined) {
            var rawCls = el.attrs['class'];
            cls = rawCls ? rawCls.trim().split(/\\s+/) : [];
            el._clsList = cls;
          }
          if (cls.indexOf(s.value) < 0) return false;
        } else if (s.type === 'id') {
          if (el.attrs.id !== s.value) return false;
        } else if (s.type === 'attr') {
          var actual = el.attrs[s.name];
          if (actual === undefined) {
            if (s.op === '!=') continue;
            return false;
          }
          if (!s.op) continue;
          var a = s.ci ? actual.toLowerCase() : actual;
          var v = s.ci ? s.value.toLowerCase() : s.value;
          if (s.op === '=') { if (a !== v) return false; }
          else if (s.op === '!=') { if (a === v) return false; }
          else if (s.op === '*=') { if (a.indexOf(v) < 0) return false; }
          else if (s.op === '^=') { if (a.slice(0, v.length) !== v) return false; }
          else if (s.op === '$=') { if (a.slice(a.length - v.length) !== v) return false; }
          else if (s.op === '~=') { if (a.split(/\\s+/).indexOf(v) < 0) return false; }
          else if (s.op === '|=') { if (a !== v && a.slice(0, v.length + 1) !== v + '-') return false; }
        } else if (s.type === 'pseudo') {
          var name = s.name;
          if (name === 'eq' || name === 'lt' || name === 'gt' || name === 'first' || name === 'last') {
            continue; // 集合型伪类在 __mm_applySetPseudos 处理
          } else if (name === 'first-child') {
            if (__mm_siblingIndex(el, false) !== 1) return false;
          } else if (name === 'last-child') {
            if (__mm_siblingIndex(el, false) !== __mm_siblingCount(el, false)) return false;
          } else if (name === 'only-child') {
            if (__mm_siblingCount(el, false) !== 1) return false;
          } else if (name === 'nth-child') {
            if (!__mm_nthMatches(__mm_siblingIndex(el, false), s.arg)) return false;
          } else if (name === 'first-of-type') {
            if (__mm_siblingIndex(el, true) !== 1) return false;
          } else if (name === 'last-of-type') {
            if (__mm_siblingIndex(el, true) !== __mm_siblingCount(el, true)) return false;
          } else if (name === 'nth-of-type') {
            if (!__mm_nthMatches(__mm_siblingIndex(el, true), s.arg)) return false;
          } else if (name === 'contains') {
            if (__mm_textOf(el, false).indexOf(__mm_unquote(s.arg)) < 0) return false;
          } else if (name === 'containsown') {
            if (__mm_textOf(el, true).indexOf(__mm_unquote(s.arg)) < 0) return false;
          } else if (name === 'has') {
            if (__mm_selectFrom([el], s.arg || '').length === 0) return false;
          } else if (name === 'not') {
            if (__mm_matches(el, __mm_parseCompound((s.arg || '').trim()))) return false;
          } else if (name === 'empty') {
            if (__mm_elementChildren(el).length > 0 || __mm_textOf(el, false) !== '') return false;
          } else if (name === 'parent') {
            if (el.children.length === 0) return false;
          }
          // 未知伪类（如 :visible）忽略，不误杀。
        }
      }
      return true;
    }

    function __mm_applySetPseudos(list, simples) {
      var out = list;
      for (var i = 0; i < simples.length; i++) {
        var s = simples[i];
        if (s.type !== 'pseudo') continue;
        if (s.name === 'first') out = out.slice(0, 1);
        else if (s.name === 'last') out = out.slice(-1);
        else if (s.name === 'eq') {
          var idx = parseInt(s.arg, 10);
          if (isNaN(idx)) { out = []; continue; }
          if (idx < 0) idx += out.length;
          out = (idx >= 0 && idx < out.length) ? [out[idx]] : [];
        } else if (s.name === 'lt') {
          var ltN = parseInt(s.arg, 10);
          out = isNaN(ltN) ? [] : out.filter(function(_, k) { return k < ltN; });
        } else if (s.name === 'gt') {
          var gtN = parseInt(s.arg, 10);
          out = isNaN(gtN) ? [] : out.filter(function(_, k) { return k > gtN; });
        }
      }
      return out;
    }

    function __mm_descendants(el, out) {
      for (var i = 0; i < el.children.length; i++) {
        var c = el.children[i];
        if (c.tag === '#text') continue;
        out.push(c);
        __mm_descendants(c, out);
      }
    }

    function __mm_selectFrom(current, selector) {
      var groups = __mm_splitTopLevel(String(selector || ''), ',')
        .map(function(g) { return g.trim(); })
        .filter(function(g) { return g !== ''; });
      if (groups.length === 0) return current;
      if (groups.length > 1) {
        var seenG = {}, merged = [];
        groups.forEach(function(g) {
          __mm_selectFrom(current, g).forEach(function(el) {
            if (!seenG[el._idx]) { seenG[el._idx] = 1; merged.push(el); }
          });
        });
        merged.sort(function(a, b) { return a._idx - b._idx; });
        return merged;
      }
      var steps = __mm_splitSelectorSteps(groups[0]);
      var list = current;
      steps.forEach(function(step) {
        var simples = __mm_parseCompound(step.compound);
        var candidates = [];
        list.forEach(function(el) {
          if (step.combinator === '>') {
            __mm_elementChildren(el).forEach(function(c) { candidates.push(c); });
          } else if (step.combinator === '+' || step.combinator === '~') {
            if (!el.parent) return;
            var sibs = __mm_elementChildren(el.parent);
            var pos = sibs.indexOf(el);
            if (pos < 0) return;
            if (step.combinator === '+') {
              if (sibs[pos + 1]) candidates.push(sibs[pos + 1]);
            } else {
              for (var k = pos + 1; k < sibs.length; k++) candidates.push(sibs[k]);
            }
          } else {
            __mm_descendants(el, candidates);
          }
        });
        var seen = {}, filtered = [];
        candidates.forEach(function(el) {
          if (seen[el._idx]) return;
          seen[el._idx] = 1;
          if (__mm_matches(el, simples)) filtered.push(el);
        });
        list = __mm_applySetPseudos(filtered, simples);
      });
      return list;
    }

    function __mm_extract(el, extract) {
      if (!el) return '';
      if (!extract) return __mm_outerHtml(el);
      var low = extract.toLowerCase();
      if (low === 'text') return __mm_textOf(el, false);
      if (low === 'owntext') return __mm_textOf(el, true);
      if (low === 'html') return __mm_innerHtml(el);
      var v = el.attrs[low];
      return v === undefined ? '' : v;
    }

    function __mm_resolveRule(html, rule) {
      var segments = String(rule === undefined || rule === null ? '' : rule).split('&&')
        .map(function(s) { return s.trim(); })
        .filter(function(s) { return s !== ''; });
      var extract = null;
      if (segments.length >= 2) {
        var last = segments[segments.length - 1];
        var low = last.toLowerCase();
        if (low === 'text' || low === 'html' || low === 'owntext') {
          extract = last;
          segments.pop();
        } else if (/^[a-zA-Z][a-zA-Z0-9_-]*$/.test(last) && !__mm_knownTags[low]) {
          extract = last;
          segments.pop();
        }
      } else if (segments.length === 1 && (segments[0] === 'Text' || segments[0] === 'Html')) {
        extract = segments[0];
        segments = [];
      }
      var root = __mm_parseHtml(html === undefined || html === null ? '' : String(html));
      var current = [root];
      for (var i = 0; i < segments.length; i++) {
        current = __mm_selectFrom(current, segments[i]);
      }
      return { elements: current, extract: extract };
    }

    function pdfh(html, rule) {
      try {
        var r = __mm_resolveRule(html, rule);
        if (r.elements.length === 0) return '';
        return __mm_extract(r.elements[0], r.extract);
      } catch (e) {
        return '';
      }
    }

    function pdfa(html, rule) {
      try {
        var r = __mm_resolveRule(html, rule);
        return r.elements.map(function(el) {
          return r.extract ? __mm_extract(el, r.extract) : __mm_outerHtml(el);
        });
      } catch (e) {
        return [];
      }
    }

    function __mm_normalizePath(path) {
      var isAbs = path.charAt(0) === '/';
      var trailing = /\\/$/.test(path) || /\\/\\.$/.test(path) || /\\/\\.\\.$/.test(path);
      var out = [];
      path.split('/').forEach(function(seg) {
        if (seg === '' || seg === '.') return;
        if (seg === '..') { out.pop(); return; }
        out.push(seg);
      });
      var result = (isAbs ? '/' : '') + out.join('/');
      if (trailing && result.charAt(result.length - 1) !== '/') result += '/';
      if (!result && isAbs) result = '/';
      return result;
    }

    function __mm_resolveUrl(value, base) {
      if (!value) return '';
      if (/^[a-zA-Z][a-zA-Z0-9+.-]*:/.test(value)) return value;
      if (!base) return value;
      var m = String(base).match(/^([a-zA-Z][a-zA-Z0-9+.-]*:)(\\/\\/[^/?#]*)?([^?#]*)/);
      if (!m) return value;
      var scheme = m[1];
      var authority = m[2] || '';
      var basePath = m[3] || '';
      if (value.slice(0, 2) === '//') return scheme + value;
      var path = value, suffix = '';
      var hashIdx = path.indexOf('#');
      if (hashIdx >= 0) { suffix = path.slice(hashIdx) + suffix; path = path.slice(0, hashIdx); }
      var qIdx = path.indexOf('?');
      if (qIdx >= 0) { suffix = path.slice(qIdx) + suffix; path = path.slice(0, qIdx); }
      var merged;
      if (path === '') {
        merged = basePath;
      } else if (path.charAt(0) === '/') {
        merged = path;
      } else {
        var dir = basePath.replace(/[^/]*$/, '');
        if (!dir && authority) dir = '/';
        merged = dir + path;
      }
      return scheme + authority + __mm_normalizePath(merged) + suffix;
    }

    function pd(html, rule, baseUrl) {
      var value = pdfh(html, rule);
      if (!value) return '';
      return __mm_resolveUrl(value.trim(), baseUrl ? String(baseUrl) : '');
    }

    function __mm_resolveSpider() {
      var spider = null;
      if (typeof __jsEvalReturn === 'function') {
        spider = __jsEvalReturn();
      }
      if (!spider && module.exports
          && (typeof module.exports === 'function'
              || (typeof module.exports === 'object'
                  && Object.keys(module.exports).length > 0))) {
        spider = module.exports;
      }
      if (!spider && globalThis.spider
          && (typeof globalThis.spider === 'object'
              || typeof globalThis.spider === 'function')) {
        spider = globalThis.spider;
      }
      if (!spider && (typeof home === 'function' || typeof search === 'function')) {
        spider = {};
        ['init', 'home', 'category', 'search', 'detail', 'play'].forEach(function(name) {
          if (typeof globalThis[name] === 'function') spider[name] = globalThis[name];
        });
      }
      // ESM class 形态（如 danmaku.mjs）：export default X / export { X as Spider }
      // 转译后 module.exports 可能是类本身、{Spider: 类} 或 {default: 类}，
      // 且方法名是 Java 风格 homeContent/detailContent/playerContent 等。
      // 统一解包 + 实例化 + 方法别名，归一到 home/category/search/detail/play。
      function unwrap(value) {
        if (typeof value === 'function') {
          try { return new value(); } catch (e) { return value; }
        }
        if (value && typeof value === 'object') {
          var inner = value.Spider || value.default || value.spider;
          var hasMethod = ['home', 'homeContent', 'search', 'searchContent',
                           'detail', 'detailContent'].some(function(name) {
            return typeof value[name] === 'function';
          });
          if (!hasMethod && inner) return unwrap(inner);
        }
        return value;
      }
      spider = unwrap(spider);
      if (!spider) {
        if (typeof rule !== 'undefined' && rule && typeof rule === 'object') {
          throw new Error('这是 drpy 规则形态脚本，需要 drpy 宿主（Phase 2b 待接入）');
        }
        throw new Error('脚本未导出 spider（无 __jsEvalReturn / module.exports / 全局函数）');
      }
      var aliases = { home: 'homeContent', category: 'categoryContent',
                      search: 'searchContent', detail: 'detailContent',
                      play: 'playerContent' };
      var detailFromContent = false;
      Object.keys(aliases).forEach(function(name) {
        if (typeof spider[name] !== 'function'
            && typeof spider[aliases[name]] === 'function') {
          spider[name] = spider[aliases[name]];
          if (name === 'detail') detailFromContent = true;
        }
      });
      if (typeof spider.home !== 'function'
          && typeof spider.homeVideoContent === 'function') {
        spider.home = spider.homeVideoContent;
      }
      __mm_spider = spider;
      globalThis.__mm_detailPrefersString = !detailFromContent
        && (typeof spider.DRPY === 'function'
            || typeof spider.getRule === 'function'
            || typeof spider.homeVod === 'function');
    }

    function __mm_isArgShapeError(error) {
      var msg = String(error && error.message || error || '');
      return /is not a function|split|startsWith|replace|substring|slice|trim|match|Cannot read/i.test(msg);
    }

    function __mm_call(method, argsJSON, callId) {
      var args = JSON.parse(argsJSON);
      try {
        var fn;
        if (method === '__mm_init') {
          fn = __mm_spider.init;
          if (typeof fn !== 'function') { __mm_done(callId, 'null'); return; }
        } else if (method === '__mm_homeVod_opt') {
          fn = __mm_spider.homeVod;
          if (typeof fn !== 'function') { __mm_done(callId, ''); return; }
        } else {
          fn = __mm_spider[method];
          if (typeof fn !== 'function') {
            __mm_fail(callId, 'spider 未实现方法 ' + method);
            return;
          }
        }
        // detail 入参形态兼容：drpy2 / CatVodOpen（含 DRPY/getRule/homeVod）期望 String vod_url，
        // Java 风格 detailContent / 传统 CatVod JS 期望 [id] 数组；首形态抛入参 TypeError 时自动切另一形态重试。
        var primaryArgs = args;
        var fallbackArgs = null;
        if (method === 'detail' && args.length === 1
            && Array.isArray(args[0]) && args[0].length > 0 && typeof args[0][0] === 'string') {
          if (globalThis.__mm_detailPrefersString) {
            primaryArgs = [args[0][0]];
            fallbackArgs = args;
          } else {
            fallbackArgs = [args[0][0]];
          }
        }
        function invokeWith(callArgs, allowFallback) {
          var result;
          try {
            result = fn.apply(__mm_spider, callArgs);
          } catch (syncErr) {
            if (allowFallback && fallbackArgs && __mm_isArgShapeError(syncErr)) {
              invokeWith(fallbackArgs, false);
              return;
            }
            __mm_fail(callId, String((syncErr && syncErr.message || syncErr) + '\\n' + (syncErr && syncErr.stack || '')));
            return;
          }
          Promise.resolve(result).then(function(value) {
            __mm_done(callId, typeof value === 'string' ? value : JSON.stringify(value === undefined ? null : value));
          }, function(error) {
            if (allowFallback && fallbackArgs && __mm_isArgShapeError(error)) {
              invokeWith(fallbackArgs, false);
              return;
            }
            __mm_fail(callId, String((error && error.message || error) + '\\n' + (error && error.stack || '')));
          });
        }
        invokeWith(primaryArgs, true);
      } catch (error) {
        __mm_fail(callId, String((error && error.message || error) + '\\n' + (error && error.stack || '')));
      }
    }
    """
}

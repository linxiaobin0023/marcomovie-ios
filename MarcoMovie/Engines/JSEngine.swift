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
typealias JSScriptLoader = (SourceConfig) async throws -> String

final class JSEngine: SourceEngine {
    let kind: SourceKind = .quickJS

    private let scriptLoader: JSScriptLoader
    private let requestHandler: JSRequestHandler
    private let callTimeout: TimeInterval
    private let localStoreDirectory: URL

    private var runtimes: [UUID: JSRuntime] = [:]
    private let lock = NSLock()

    init(scriptLoader: JSScriptLoader? = nil,
         requestHandler: JSRequestHandler? = nil,
         callTimeout: TimeInterval = 30,
         localStoreDirectory: URL? = nil) {
        self.scriptLoader = scriptLoader ?? { config in
            try await JSScriptCache.shared.load(config: config)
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
        let result = try CmsParser.parseHome(data: Data(json.utf8))
        AppLogger.shared.log("JS", "home 源=\(config.name) 分类=\(result.categories.count) 条目=\(result.items.count)")
        if result.categories.isEmpty && result.items.isEmpty {
            throw EngineError.emptyResult("JS 源「\(config.name)」首页没有返回分类和条目")
        }
        return result
    }

    func category(config: SourceConfig, categoryId: String, page: Int) async throws -> [MediaItem] {
        let pg = max(page, 1)
        let json = try await call(config: config, method: "category",
                                  args: [categoryId, pg, false, [String: String]()])
        let items = try CmsParser.parseList(data: Data(json.utf8))
        AppLogger.shared.log("JS", "category 源=\(config.name) tid=\(categoryId) pg=\(pg) 条目=\(items.count)")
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
        return try Self.parsePlayResult(json: json, config: config, episode: episode)
    }

    /// play 返回：{parse, url, header, format}。url 可能是字符串，
    /// 也可能是 [名称, 地址, 名称, 地址…] 交替数组（多清晰度），取第一个 http 地址。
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
            throw EngineError.emptyResult("JS 源「\(config.name)」play 没有返回播放地址")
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
        let format = SubscriptionParser.stringValue(dict["format"])
        var result = try makePlayResult(url: urlString, headers: headers, config: config, episode: episode)
        if let format { result.format = format }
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
        let script = try await scriptLoader(config)
        let runtime = runtime(for: config, script: script)
        return try await runtime.call(method: method, args: args, ext: config.ext ?? "", timeout: callTimeout)
    }

    private func runtime(for config: SourceConfig, script: String) -> JSRuntime {
        let hash = Self.md5Hex(script)
        lock.lock()
        defer { lock.unlock() }
        if let existing = runtimes[config.id], existing.scriptHash == hash {
            return existing
        }
        let runtime = JSRuntime(config: config,
                                script: script,
                                scriptHash: hash,
                                requestHandler: requestHandler,
                                localStoreDirectory: localStoreDirectory)
        runtimes[config.id] = runtime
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
        return lower.hasSuffix(".js") || lower.contains(".js?")
    }

    func load(config: SourceConfig) async throws -> String {
        guard let urlString = Self.scriptURL(for: config), let url = URL(string: urlString) else {
            throw EngineError.invalidConfig("JS 源「\(config.name)」的 api 不是脚本地址：\(config.api)")
        }
        let cacheFile = directory.appendingPathComponent("\(JSEngine.md5Hex(urlString)).js")
        let cached = try? String(contentsOf: cacheFile, encoding: .utf8)
        if let cached, let attrs = try? FileManager.default.attributesOfItem(atPath: cacheFile.path),
           let modified = attrs[.modificationDate] as? Date,
           Date().timeIntervalSince(modified) < ttl {
            return cached
        }
        do {
            let script = try await HTTPClient.shared.getString(url: url, headers: config.headers)
            guard !script.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                throw EngineError.emptyResult("JS 脚本下载为空：\(urlString)")
            }
            try? script.write(to: cacheFile, atomically: true, encoding: .utf8)
            AppLogger.shared.log("JS", "脚本已下载并缓存 源=\(config.name) \(script.count) 字符")
            return script
        } catch {
            if let cached {
                AppLogger.shared.log("JS", "脚本刷新失败，用旧缓存 源=\(config.name)：\(error.localizedDescription)")
                return cached
            }
            throw EngineError.network("JS 脚本下载失败：\(error.localizedDescription)")
        }
    }
}

// MARK: - JS 运行时（单源一个 JSContext，串行队列）

private final class JSRuntime {
    let scriptHash: String
    private let config: SourceConfig
    private let script: String
    private let requestHandler: JSRequestHandler
    private let localFile: URL
    private let queue = DispatchQueue(label: "app.marcomovie.js-runtime")

    private var context: JSContext?
    private var initialized = false
    private var localValues: [String: String] = [:]
    private var pending: [String: CheckedContinuation<String, Error>] = [:]
    private var timers: [String: DispatchWorkItem] = [:]
    private var lastException: String?

    init(config: SourceConfig,
         script: String,
         scriptHash: String,
         requestHandler: @escaping JSRequestHandler,
         localStoreDirectory: URL) {
        self.config = config
        self.script = script
        self.scriptHash = scriptHash
        self.requestHandler = requestHandler
        self.localFile = localStoreDirectory.appendingPathComponent("\(config.id.uuidString).json")
        if let data = try? Data(contentsOf: localFile),
           let dict = try? JSONSerialization.jsonObject(with: data) as? [String: String] {
            localValues = dict
        }
    }

    /// 调用 spider 方法，返回结果 JSON 字符串。超时抛 EngineError.network（可读）。
    func call(method: String, args: [Any], ext: String, timeout: TimeInterval) async throws -> String {
        try await withCheckedThrowingContinuation { continuation in
            let callId = UUID().uuidString
            queue.async { [weak self] in
                guard let self else {
                    continuation.resume(throwing: EngineError.parse("JS 运行时已释放"))
                    return
                }
                self.pending[callId] = continuation
                // 超时兜底：JS 无中断 API，超时只放弃等待，底层继续跑完。
                let timer = DispatchWorkItem { [weak self] in
                    guard let self else { return }
                    self.queue.async {
                        if let pending = self.pending.removeValue(forKey: callId) {
                            AppLogger.shared.log("JS", "调用超时 源=\(self.config.name) method=\(method) timeout=\(Int(timeout))s")
                            pending.resume(throwing: EngineError.network("JS 源「\(self.config.name)」\(method) 调用超时（\(Int(timeout))s）"))
                        }
                    }
                }
                DispatchQueue.global().asyncAfter(deadline: .now() + timeout, execute: timer)

                do {
                    try self.ensureContext()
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
                } catch {
                    self.finish(callId: callId, result: .failure(error))
                }
            }
        }
    }

    private func finish(callId: String, result: Result<String, Error>) {
        // finish 始终在 queue 上调用（invoke 回调经 __mm_done 转回 queue）。
        guard let continuation = pending.removeValue(forKey: callId) else { return }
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

    private func ensureContext() throws {
        if context != nil { return }
        guard let ctx = JSContext() else {
            throw EngineError.parse("无法创建 JavaScriptCore 上下文")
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
        context = ctx

        lastException = nil
        _ = ctx.evaluateScript(Self.prelude, withSourceURL: URL(string: "marcomovie://js-prelude.js"))
        if let exception = lastException {
            context = nil
            throw EngineError.parse("JS 宿主桥初始化失败：\(exception)")
        }
        lastException = nil
        _ = ctx.evaluateScript(Self.preprocess(script),
                               withSourceURL: URL(string: "marcomovie://spider-\(config.id.uuidString).js"))
        if let exception = lastException {
            context = nil
            AppLogger.shared.log("JS", "脚本加载异常 源=\(config.name)：\(exception)")
            throw EngineError.parse("JS 源「\(config.name)」脚本加载失败：\(exception)")
        }
        lastException = nil
        _ = ctx.evaluateScript("__mm_resolveSpider()")
        if let exception = lastException {
            context = nil
            throw EngineError.parse("JS 源「\(config.name)」spider 导出解析失败：\(exception)")
        }
        AppLogger.shared.log("JS", "运行时就绪 源=\(config.name)")
    }

    /// ESM 基础转译 + drpy 规则形态识别提示。
    private static func preprocess(_ script: String) -> String {
        var text = script
        if text.contains("export default") {
            text = text.replacingOccurrences(of: "export default", with: "module.exports =")
        }
        // export function/const/let/var/class → 去掉 export 前缀。
        if let regex = try? NSRegularExpression(pattern: "(?m)^\\s*export\\s+(?=(function|const|let|var|class)\\b)") {
            text = regex.stringByReplacingMatches(
                in: text,
                range: NSRange(text.startIndex..., in: text),
                withTemplate: ""
            )
        }
        return text
    }

    private func installBridge(_ ctx: JSContext) {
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
        if let data = try? JSONSerialization.data(withJSONObject: localValues) {
            try? data.write(to: localFile, options: .atomic)
        }
    }

    // MARK: req 执行

    private func performRequestSync(requestJSON: String) -> String {
        let semaphore = DispatchSemaphore(value: 0)
        var result = Self.responseJSON(status: 0, headers: [:], body: "")
        Task.detached { [weak self] in
            if let self {
                result = await self.performRequest(requestJSON: requestJSON)
            }
            semaphore.signal()
        }
        // 同步 req 阻塞 JS queue 等网络；超时由请求自身 timeout 兜底，再加 5s 宽限。
        let timeout = Self.requestTimeout(requestJSON: requestJSON) + 5
        if semaphore.wait(timeout: .now() + timeout) == .timedOut {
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

    function __mm_resolveSpider() {
      var spider = null;
      if (typeof __jsEvalReturn === 'function') {
        spider = __jsEvalReturn();
      }
      if (!spider && module.exports && typeof module.exports === 'object'
          && Object.keys(module.exports).length > 0) {
        spider = module.exports;
      }
      if (!spider && globalThis.spider && typeof globalThis.spider === 'object') {
        spider = globalThis.spider;
      }
      if (!spider && (typeof home === 'function' || typeof search === 'function')) {
        spider = {};
        ['init', 'home', 'category', 'search', 'detail', 'play'].forEach(function(name) {
          if (typeof globalThis[name] === 'function') spider[name] = globalThis[name];
        });
      }
      if (!spider) {
        if (typeof rule !== 'undefined' && rule && typeof rule === 'object') {
          throw new Error('这是 drpy 规则形态脚本，需要 drpy 宿主（Phase 2b 待接入）');
        }
        throw new Error('脚本未导出 spider（无 __jsEvalReturn / module.exports / 全局函数）');
      }
      __mm_spider = spider;
    }

    function __mm_call(method, argsJSON, callId) {
      var args = JSON.parse(argsJSON);
      try {
        var fn;
        if (method === '__mm_init') {
          fn = __mm_spider.init;
          if (typeof fn !== 'function') { __mm_done(callId, 'null'); return; }
        } else {
          fn = __mm_spider[method];
          if (typeof fn !== 'function') {
            __mm_fail(callId, 'spider 未实现方法 ' + method);
            return;
          }
        }
        var result = fn.apply(__mm_spider, args);
        Promise.resolve(result).then(function(value) {
          __mm_done(callId, typeof value === 'string' ? value : JSON.stringify(value === undefined ? null : value));
        }, function(error) {
          __mm_fail(callId, String((error && error.message || error) + '\n' + (error && error.stack || '')));
        });
      } catch (error) {
        __mm_fail(callId, String((error && error.message || error) + '\n' + (error && error.stack || '')));
      }
    }
    """
}

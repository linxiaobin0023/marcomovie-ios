import Foundation

/// 导入阶段准备插件，浏览阶段只读取导入结果并调用 Spider。
final class CspEngine: SourceEngine {
    static let shared = CspEngine(runtime: NativeJvmRuntime.shared)
    let kind: SourceKind = .cspJar

    private let runtime: JvmRuntime
    private let jars: CspJarStore
    private let callTimeout: TimeInterval
    private let lock = NSLock()
    private var degraded = Set<UUID>()

    /// 仅从 CspWorker 队列访问。刷新订阅可复用 id，但 jar、类名和 ext 都可能变更。
    private struct Spider {
        let convertedJar: URL
        let api: String
        let ext: String?
        let handle: String
    }
    private var spiders: [UUID: Spider] = [:]

    init(runtime: JvmRuntime, callTimeout: TimeInterval = 20) {
        self.runtime = runtime
        self.jars = CspJarStore(runtime: runtime)
        self.callTimeout = callTimeout
    }

    // MARK: - 导入与恢复

    /// 在发布新源时同步登记任务，下载和转换在后台执行。重新启动仅补缺失的缓存。
    @discardableResult
    func scheduleImports(for sites: [SourceConfig], restore: Bool = false) -> [CspJarStore.ImportTask] {
        var seen = Set<CspJarReference>()
        var tasks: [CspJarStore.ImportTask] = []
        for site in sites where site.kind == .cspJar && site.enabled {
            guard let ref = CspJarReference(site), seen.insert(ref).inserted else { continue }
            tasks.append(jars.schedule(ref, restore: restore))
        }
        return tasks
    }

    func prepareJars(for sites: [SourceConfig]) async {
        for task in scheduleImports(for: sites) {
            // 单个插件失败由其关联源逐站返回，其他插件仍可完成导入。
            _ = await task.result
        }
    }

    func prepareJar(config: SourceConfig, data: Data? = nil) async throws -> DexConversionPipeline.PreparedJar {
        guard let ref = CspJarReference(config) else {
            throw EngineError.invalidConfig("CSP 源缺少 jar 地址")
        }
        return try await jars.schedule(ref, restore: false, data: data).value
    }

    func release(sourceID: UUID) {
        CspWorker.enqueue { self.destroy(sourceID) }
    }

    // MARK: - SourceEngine

    func home(config: SourceConfig) async throws -> (categories: [MediaCategory], items: [MediaItem]) {
        let page = try await loadHome(config: config)
        return (page.categories, page.items)
    }

    // 自测直接记录本次调用的来源，避免另存“最后一次结果”导致多站并发串号。
    func loadHome(config: SourceConfig) async throws -> (
        categories: [MediaCategory], items: [MediaItem], itemSource: String?
    ) {
        try await withSpider(config, method: "homeContent") { [runtime] handle in
            let json = try runtime.invokeSpider(handle: handle, method: "homeContent", argsJSON: "[true]")
            let home = try CspResultParser.parseHome(json: json)
            if !home.items.isEmpty { return (home.categories, home.items, "homeContent") }

            // 三次请求共享一个实例、串行队列和超时预算。可选推荐接口可能返回空串或异常。
            try self.checkAvailability(config)
            do {
                let video = try runtime.invokeSpider(handle: handle, method: "homeVideoContent", argsJSON: "[]")
                if !video.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    let items = try CspResultParser.parseList(json: video)
                    if !items.isEmpty { return (home.categories, items, "homeVideoContent") }
                }
            } catch {
                guard !home.categories.isEmpty else { throw error }
                AppLogger.shared.log("CSP", "\(config.name) homeVideoContent 失败，尝试首分类")
            }
            guard let first = home.categories.first else {
                throw EngineError.emptyResult("CSP 源「\(config.name)」首页没有返回分类和条目")
            }

            try self.checkAvailability(config)
            do {
                let items = try self.categoryPage(handle: handle, id: first.id, page: 1, mediaOnly: true)
                if !items.isEmpty { return (home.categories, items, "categoryContent") }
            } catch {
                AppLogger.shared.log("CSP", "\(config.name) 首分类补取失败，保留分类列表")
            }
            // 推荐接口失败时仍保留分类列表，用户可以继续点分类浏览。
            // 失败信息已写入日志，不能用它掩盖可用的分类入口。
            return (home.categories, [], nil)
        }
    }

    func category(config: SourceConfig, categoryId: String, page: Int) async throws -> [MediaItem] {
        try await withSpider(config, method: "categoryContent") { handle in
            try self.categoryPage(handle: handle, id: categoryId, page: page, mediaOnly: false)
        }
    }

    private func categoryPage(handle: String, id: String, page: Int, mediaOnly: Bool) throws -> [MediaItem] {
        let json = try invoke(handle: handle, method: "categoryContent",
                              args: [id, String(page), false, [String: String]()])
        return try CspResultParser.parseList(json: json, mediaOnly: mediaOnly)
    }

    func search(config: SourceConfig, keyword: String, page: Int) async throws -> [MediaItem] {
        let json = try await invoke(config: config, method: "searchContent",
                                    args: [keyword, false, String(page)])
        return try CspResultParser.parseList(json: json)
    }

    func detail(config: SourceConfig, itemId: String) async throws -> MediaDetail {
        let json = try await invoke(config: config, method: "detailContent", args: [[itemId]])
        return try CspResultParser.parseDetail(json: json, fallbackId: itemId)
    }

    func playerContent(config: SourceConfig, episode: PlayEpisode) async throws -> String {
        try await invoke(config: config, method: "playerContent",
                         args: [episode.flag ?? "", episode.urlHint, [String]()])
    }

    func play(config: SourceConfig, episode: PlayEpisode) async throws -> PlayResult {
        let json = try await playerContent(config: config, episode: episode)
        do {
            return try CspResultParser.parsePlay(json: json, episode: episode)
        } catch let page as PlaySniffNeeded {
            return try await resolvePage(page)
        }
    }

    func resolvePage(_ page: PlaySniffNeeded) async throws -> PlayResult {
        try await WebViewEngine.sniff(url: page.url, headers: page.headers, timeout: callTimeout)
    }

    // MARK: - 串行 Spider 调用

    static func spiderClassName(api: String) -> String {
        if api.hasPrefix("csp_") {
            return "com.github.catvod.spider." + String(api.dropFirst(4))
        }
        return api
    }

    private func invoke(config: SourceConfig, method: String, args: [Any]) async throws -> String {
        try await withSpider(config, method: method) { handle in
            try self.invoke(handle: handle, method: method, args: args)
        }
    }

    private func invoke(handle: String, method: String, args: [Any]) throws -> String {
        let argsJSON = String(decoding: try JSONSerialization.data(withJSONObject: args), as: UTF8.self)
        return try runtime.invokeSpider(handle: handle, method: method, argsJSON: argsJSON)
    }

    private func checkAvailability(_ config: SourceConfig) throws {
        guard !lock.withLock({ degraded.contains(config.id) }) else {
            throw EngineError.network("CSP 源「\(config.name)」上次调用超时，暂时不可用")
        }
    }

    private func withSpider<T>(_ config: SourceConfig, method: String,
                               call: @escaping (String) throws -> T) async throws -> T {
        let jar = try jars.prepared(for: config).convertedJar
        try checkAvailability(config)
        let seconds = method == "searchContent" ? min(15, callTimeout) : callTimeout
        do {
            return try await CspWorker.run(timeout: seconds, stage: "「\(config.name)」\(method)") {
                let handle = try self.spiderHandle(config: config, convertedJar: jar)
                // createSpider 本身也可能在插件 init 中耗时，迟到的结果不继续发请求。
                try self.checkAvailability(config)
                return try call(handle)
            }
        } catch let timeout as CspWorker.Timeout {
            if timeout.started {
                // 无法中断正在运行的插件；队列恢复后释放迟到的句柄，再允许重试。
                _ = lock.withLock { degraded.insert(config.id) }
                CspWorker.enqueue {
                    self.destroy(config.id)
                    _ = self.lock.withLock { self.degraded.remove(config.id) }
                }
            }
            throw EngineError.network(timeout.localizedDescription)
        }
    }

    private func spiderHandle(config: SourceConfig, convertedJar: URL) throws -> String {
        if let existing = spiders[config.id] {
            if existing.convertedJar == convertedJar, existing.api == config.api, existing.ext == config.ext {
                return existing.handle
            }
            destroy(config.id)
        }
        let handle = try runtime.createSpider(convertedJar: convertedJar,
                                              className: Self.spiderClassName(api: config.api),
                                              ext: config.ext)
        spiders[config.id] = Spider(convertedJar: convertedJar, api: config.api, ext: config.ext, handle: handle)
        return handle
    }

    private func destroy(_ id: UUID) {
        if let spider = spiders.removeValue(forKey: id) {
            runtime.destroySpider(handle: spider.handle)
        }
    }
}

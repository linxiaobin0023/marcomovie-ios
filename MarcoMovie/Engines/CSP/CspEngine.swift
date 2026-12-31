import Combine
import Foundation

/// CSP jar 源引擎（线 C 骨架，设计见同目录 DESIGN.md）。
///
/// 已实现：jar 下载与 md5 缓存、清单探查（dex/.so/assets）、
/// 转换状态机、Spider 类名推导、CatVod JSON 结果解析（CspResultParser）。
/// JVM 已接线：默认 runtime 为 NativeJvmRuntime（OpenJDK Zero + host.jar，
/// MM_CSP_JVM 未开启的降级构建里它明确抛 notImplemented）。
///
/// 配置语义：`config.api` = "csp_<类名后缀>"（如 csp_XPath），
/// `config.jar` = jar 地址（site.jar 或订阅顶层 spider），`config.ext` = 扩展参数。
final class CspEngine: SourceEngine {
    let kind: SourceKind = .cspJar

    private struct HandleRecord {
        let handle: String
        var lastUsed: Date
    }

    private struct CachedJarIndexEntry: Codable {
        let md5: String
        let wasGuardUnwrapped: Bool
        let dexEntries: [String]
        let nativeLibraries: [String]
        let hasAssets: Bool
        let checkedAt: Date
    }

    private let runtime: JvmRuntime
    /// 源 id → Spider 实例句柄（带 LRU 上限 16，防止 Zero JVM 堆长期累积旧插件实例）。
    private var handles: [UUID: HandleRecord] = [:]
    private let maxCachedHandles = 16
    /// 并发 prepareJar 去重（相同 jar URL 只下载/准备一次）。
    private var inFlightPreparations: [String: Task<(URL, CspJarManifest), Error>] = [:]
    /// jar md5 → 转换状态（UI 徽标数据源，合并时接 Features 层）。
    private(set) var conversionStates: [String: CspConversionState] = [:]
    private let lock = NSLock()
    /// URL 级缓存有效期（6 小时内同一 URL 且本地 spider.jar 完好则零网络秒复用）。
    private static let jarURLCacheTTL: TimeInterval = 6 * 3600

    init(runtime: JvmRuntime = NativeJvmRuntime()) {
        self.runtime = runtime
        CspCrashGuard.checkOnLaunch()
    }

    // MARK: - SourceEngine

    func home(config: SourceConfig) async throws -> (categories: [MediaCategory], items: [MediaItem]) {
        let page = try await loadHome(config: config)
        return (page.categories, page.items)
    }

    /// 自测直接记录本次条目来源（homeContent/homeVideoContent/categoryContent），
    /// 避免另存“最后一次结果”导致多站串号（移植 Codex 269c299 itemSource）。
    func loadHome(config: SourceConfig) async throws -> (
        categories: [MediaCategory], items: [MediaItem], itemSource: String?
    ) {
        let json = try await invoke(config: config, method: "homeContent", args: [true])
        SourceFilterDefinitionStore.shared.record(
            SourceFilterParser.parse(json: json), for: config)
        var result = try CspResultParser.parseHome(json: json)
        var itemSource: String? = result.items.isEmpty ? nil : "homeContent"
        if result.items.isEmpty {
            // CatVod 语义：homeContent 只回分类+筛选器，推荐条目在
            // homeVideoContent（安卓 CspEngine.home/homeVideos 双方法、
            // 本工程 Python bootstrap 同招）。失败静默降级，不把
            // 「分类有、条目空」的可用源打成 error。
            if let videoJSON = try? await invoke(
                config: config, method: "homeVideoContent", args: []),
               !videoJSON.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
               let videoItems = try? CspResultParser.parseList(json: videoJSON),
               !videoItems.isEmpty {
                result = (result.categories, videoItems)
                itemSource = "homeVideoContent"
            }
        }
        if result.items.isEmpty, !result.categories.isEmpty {
            // 二级兜底：APP 类 spider 的 homeVideoContent 常回空，
            // 条目只在 categoryContent 出；部分源首分类为配置/公告空 tab，
            // 顺次试前 3 个分类直到拿到非空条目，失败静默。
            for cat in result.categories.prefix(3) {
                if let catJSON = try? await invoke(
                    config: config, method: "categoryContent",
                    args: [cat.id, "1", false, [String: String]()]),
                   let catItems = try? CspResultParser.parseList(json: catJSON, mediaOnly: true),
                   !catItems.isEmpty {
                    result = (result.categories, catItems)
                    itemSource = "categoryContent"
                    AppLogger.shared.log(
                        "CSP", "home 分类兜底 源=\(config.name) 分类=\(cat.name) 条目=\(catItems.count)")
                    break
                }
            }
        }
        AppLogger.shared.log(
            "CSP", "home 源=\(config.name) 分类=\(result.categories.count) 条目=\(result.items.count) 来源=\(itemSource ?? "-")")
        return (result.categories, result.items, itemSource)
    }

    var supportsRemoteFilter: Bool { true }

    func category(config: SourceConfig, categoryId: String, page: Int) async throws -> [MediaItem] {
        try await category(config: config, categoryId: categoryId,
                           page: page, extend: [:])
    }

    func category(config: SourceConfig, categoryId: String, page: Int,
                  extend: [String: String]) async throws -> [MediaItem] {
        // Spider.categoryContent(tid, pg, filter, extend)
        let json = try await invoke(
            config: config, method: "categoryContent",
            args: [categoryId, String(page), !extend.isEmpty, extend])
        SourceFilterDefinitionStore.shared.record(
            SourceFilterParser.parse(json: json), for: config)
        return try CspResultParser.parseList(json: json)
    }

    func search(config: SourceConfig, keyword: String, page: Int) async throws -> [MediaItem] {
        // Spider.searchContent(key, quick, pg)
        let json = try await invoke(
            config: config, method: "searchContent",
            args: [keyword, false, String(page)])
        return try CspResultParser.parseList(json: json)
    }

    func detail(config: SourceConfig, itemId: String) async throws -> MediaDetail {
        let json = try await invoke(config: config, method: "detailContent", args: [[itemId]])
        return try CspResultParser.parseDetail(json: json, fallbackId: itemId)
    }

    func play(config: SourceConfig, episode: PlayEpisode) async throws -> PlayResult {
        // Spider.playerContent(flag, id, vipFlags)
        let json = try await invoke(
            config: config, method: "playerContent",
            args: [episode.flag ?? "", episode.urlHint, [String]()])
        do {
            return try CspResultParser.parsePlay(
                json: json, episode: episode, localProxyPort: runtime.proxyPort())
        } catch let page as PlaySniffNeeded {
            // parse=1 / jx=1 在 JVM 队列外走订阅 parses 或 WebView 嗅探（移植 Codex 269c299），弹幕地址回填不丢。
            return try await PlayParseResolver.resolve(page: page, config: config)
        }
    }

    func syncCloudCookiesIfStarted(_ payloadJSON: String) {
        guard runtime.isStarted else { return }
        CspWorker.enqueue { [runtime] in
            runtime.syncCloudCookies(payloadJSON)
        }
    }

    /// 网盘 Cookie 更新后销毁全部缓存 Spider 实例：部分 spider 在
    /// init 时读一次 cookie 存静态字段，同进程重试仍用旧/空 cookie。
    /// 销毁经 CspWorker 串行队列排在 syncCloudCookies 之后，
    /// 下次 invoke 重建实例必读到新凭据。
    func invalidateSpiderHandles() {
        let stale: [String] = lock.withLock {
            let all = handles.values.map(\.handle)
            handles.removeAll()
            return all
        }
        guard runtime.isStarted else { return }
        for handle in stale {
            CspWorker.enqueue { [runtime] in runtime.destroySpider(handle: handle) }
        }
    }

    func resolvePage(_ page: PlaySniffNeeded) async throws -> PlayResult {
        var result = try await WebViewEngine.sniff(url: page.url, headers: page.headers)
        if result.danmakuURL == nil { result.danmakuURL = page.danmakuURL }
        if result.subtitleURL == nil { result.subtitleURL = page.subtitleURL }
        return result
    }

    // MARK: - jar 准备（md5/URL 缓存命中零下载 → 探查/解壳 → 按需懒转译秒就绪）

    /// 确保 jar 已落盘就绪，返回可供 SpiderHost 加载的 jar 路径（直接返回 spider.jar 走 LazyDexClassLoader，
    /// 若磁盘已有同版本全量 converted.jar 亦可复用；冷启不再卡死 160 秒全量转译）。
    func prepareJar(config: SourceConfig) async throws -> (convertedJar: URL, manifest: CspJarManifest) {
        guard let jarURLString = config.jar, let jarURL = URL(string: jarURLString) else {
            throw EngineError.invalidConfig("CSP 源缺少 jar 地址（config.jar 为空）")
        }

        // 1. 优先用配置自带 ;md5; 直接命中本地缓存（0ms 网络！）
        if let expectedMD5 = config.jarMD5?.lowercased(),
           let cached = loadReadyLocalJar(md5: expectedMD5) {
            setState(.ready(needsNative: cached.manifest.needsNative), md5: expectedMD5)
            return cached
        }

        // 2. 查本地 URL 索引（6 小时内校验过且本地文件完好则零下载秒复用）；
        // 配置带 ;md5; 时索引 md5 必须与期望一致，否则不许用
        // 同 URL 的旧/异版 jar 冒充期望版本。
        if let idx = LocalCache.shared.lookup(
            namespace: "csp_jarurl", key: jarURLString, as: CachedJarIndexEntry.self
        ).value,
           config.jarMD5 == nil
            || idx.md5.lowercased() == config.jarMD5?.lowercased(),
           let cached = loadReadyLocalJar(md5: idx.md5, fallbackEntry: idx) {
            setState(.ready(needsNative: cached.manifest.needsNative), md5: idx.md5)
            return cached
        }

        // 3. 合并同一 URL 的并发下载/解壳任务，防止多源共用同一 spider.jar 重复拉取
        let task: Task<(URL, CspJarManifest), Error> = lock.withLock {
            if let existing = inFlightPreparations[jarURLString] {
                return existing
            }
            let created = Task<(URL, CspJarManifest), Error> { [weak self] in
                guard let self else { throw CancellationError() }
                return try await self.downloadAndStageJar(jarURLString: jarURLString, jarURL: jarURL, expectedMD5: config.jarMD5?.lowercased())
            }
            inFlightPreparations[jarURLString] = created
            return created
        }
        defer {
            lock.withLock {
                if inFlightPreparations[jarURLString] == task {
                    inFlightPreparations.removeValue(forKey: jarURLString)
                }
            }
        }
        return try await task.value
    }

    private func loadReadyLocalJar(md5: String, fallbackEntry: CachedJarIndexEntry? = nil) -> (convertedJar: URL, manifest: CspJarManifest)? {
        guard let dir = try? DexConversionPipeline.jarDirectory(md5: md5) else { return nil }
        let fm = FileManager.default
        let spiderJar = dir.appendingPathComponent("spider.jar")
        let convertedJar = dir.appendingPathComponent("converted.jar")
        let hasConverted = DexConversionPipeline.isConverted(md5: md5)
        let targetJar: URL
        if hasConverted {
            targetJar = convertedJar
        } else if fm.fileExists(atPath: spiderJar.path) {
            targetJar = spiderJar
        } else {
            return nil
        }

        // 旧版缓存的 spider.jar 是未解壳的守卫壳原包（真类在加密 assets 里），
        // LazyDex 直接加载会 ClassNotFound *Guard。命中缓存时探查并原地解壳。
        var unwrappedManifest: CspJarManifest?
        if let raw = try? Data(contentsOf: spiderJar),
           let probed = try? DexConversionPipeline.probeManifest(jarData: raw),
           !probed.guardEntries.isEmpty {
            if hasConverted {
                // converted.jar 内是解壳后的真类（无 Guard 后缀），
                // 旧 meta 无 wasGuardUnwrapped 字段时靠探查补标记，
                // 否则 createSpider 按 *Guard 找类必 ClassNotFound。
                var m = probed
                m.wasGuardUnwrapped = true
                unwrappedManifest = m
            }
            let unwrapped: Data? = hasConverted ? nil : {
                do { return try GuardDecryptor.unwrapGuardJar(jarData: raw, manifest: probed) }
                catch { return nil }
            }()
            if let unwrapped {
                try? unwrapped.write(to: spiderJar, options: .atomic)
                var m = (try? DexConversionPipeline.probeManifest(jarData: unwrapped)) ?? probed
                m.wasGuardUnwrapped = true
                unwrappedManifest = m
                AppLogger.shared.log("CSP", "缓存守卫壳原地解壳 md5=\(md5) 真jar=\(unwrapped.count)字节")
            }
        }

        if let metaData = try? Data(contentsOf: dir.appendingPathComponent("meta.json")),
           let meta = try? JSONDecoder().decode(CspJarMeta.self, from: metaData),
           // meta 记录的 md5 必须与目录 md5 一致，防缓存被替换后
           // 仍按期望版本加载异版 jar。
           meta.md5.lowercased() == md5.lowercased() {
            var manifest = unwrappedManifest ?? CspJarManifest(
                dexEntries: meta.dexEntries,
                nativeLibraries: meta.nativeLibraries,
                hasAssets: meta.hasAssets
            )
            manifest.wasGuardUnwrapped = unwrappedManifest?.wasGuardUnwrapped
                ?? fallbackEntry?.wasGuardUnwrapped ?? meta.wasGuardUnwrapped ?? false
            return (targetJar, manifest)
        }
        if let unwrappedManifest {
            return (targetJar, unwrappedManifest)
        }
        if let fallbackEntry {
            var manifest = CspJarManifest(
                dexEntries: fallbackEntry.dexEntries,
                nativeLibraries: fallbackEntry.nativeLibraries,
                hasAssets: fallbackEntry.hasAssets
            )
            manifest.wasGuardUnwrapped = fallbackEntry.wasGuardUnwrapped
            return (targetJar, manifest)
        }
        return nil
    }

    private func downloadAndStageJar(jarURLString: String, jarURL: URL, expectedMD5: String? = nil) async throws -> (URL, CspJarManifest) {
        CspConversionCenter.shared.update(md5: jarURLString, state: .downloading)
        let data: Data
        do {
            data = try await HTTPClient.shared.getData(url: jarURL)
        } catch let error as HTTPError {
            CspConversionCenter.shared.update(md5: jarURLString, state: .notStarted)
            throw EngineError.network("jar 下载失败（\(error.localizedDescription)）：\(jarURLString)")
        } catch let error as EngineError {
            CspConversionCenter.shared.update(md5: jarURLString, state: .notStarted)
            throw error
        } catch {
            CspConversionCenter.shared.update(md5: jarURLString, state: .notStarted)
            throw EngineError.network("jar 下载失败：\(error.localizedDescription)")
        }

        let md5 = DexConversionPipeline.md5Hex(of: data)
        // ;md5; 强校验：下载内容与配置期望不一致（源站换包/
        // 中间人/截断）直接拒绝，不落盘、不写索引、不加载。
        if let expectedMD5, !expectedMD5.isEmpty, md5 != expectedMD5 {
            CspConversionCenter.shared.update(md5: jarURLString, state: .notStarted)
            AppLogger.shared.log("CSP", "jar md5 校验失败 期望=\(expectedMD5) 实际=\(md5)，拒绝加载")
            throw EngineError.network("jar 校验失败：下载内容 md5 与订阅配置不一致，已拒绝加载。")
        }
        CspConversionCenter.shared.update(md5: jarURLString, state: .notStarted)
        var manifest = try DexConversionPipeline.probeManifest(jarData: data)
        var jarData = data
        if let unwrapped = try GuardDecryptor.unwrapGuardJar(
            jarData: data, manifest: manifest) {
            jarData = unwrapped
            manifest = try DexConversionPipeline.probeManifest(jarData: unwrapped)
            manifest.wasGuardUnwrapped = true
            AppLogger.shared.log(
                "CSP", "守卫壳解壳成功 md5=\(md5) 真jar=\(unwrapped.count)字节 "
                    + "dex=\(manifest.dexEntries.count)")
        }
        let dir = try DexConversionPipeline.jarDirectory(md5: md5)
        let jarFile = dir.appendingPathComponent("spider.jar")
        let convertedJar = dir.appendingPathComponent("converted.jar")

        // 仅当 spider.jar 不存在或大小变化时落盘，避免重复覆盖整个 2-3MB 文件。
        let existingSize = (try? FileManager.default.attributesOfItem(atPath: jarFile.path)[.size] as? Int) ?? -1
        if existingSize != jarData.count {
            try jarData.write(to: jarFile, options: .atomic)
        }

        let meta = CspJarMeta(
            md5: md5, sourceURL: jarURLString,
            dexEntries: manifest.dexEntries,
            nativeLibraries: manifest.nativeLibraries,
            hasAssets: manifest.hasAssets,
            wasGuardUnwrapped: manifest.wasGuardUnwrapped,
            converterVersion: DexConversionPipeline.converterVersion,
            convertedAt: Date(),
            conversionSeconds: 0)
        if let encoded = try? JSONEncoder().encode(meta) {
            try? encoded.write(to: dir.appendingPathComponent("meta.json"), options: .atomic)
        }

        let indexEntry = CachedJarIndexEntry(
            md5: md5,
            wasGuardUnwrapped: manifest.wasGuardUnwrapped,
            dexEntries: manifest.dexEntries,
            nativeLibraries: manifest.nativeLibraries,
            hasAssets: manifest.hasAssets,
            checkedAt: Date()
        )
        LocalCache.shared.store(
            indexEntry,
            namespace: "csp_jarurl",
            key: jarURLString,
            ttl: Self.jarURLCacheTTL,
            staleTTL: Self.jarURLCacheTTL
        )

        let readyJar = DexConversionPipeline.isConverted(md5: md5) ? convertedJar : jarFile
        setState(.ready(needsNative: manifest.needsNative), md5: md5)
        AppLogger.shared.log(
            "CSP", "jar 就绪（按需单类转译）md5=\(md5) dex=\(manifest.dexEntries.count) "
                + "needsNative=\(manifest.needsNative)")
        return (readyJar, manifest)
    }

    // MARK: - 内部

    /// csp_XPath → com.github.catvod.spider.XPath；已是完整类名则原样用。
    static func spiderClassName(api: String) -> String {
        if api.hasPrefix("csp_") {
            return "com.github.catvod.spider." + String(api.dropFirst(4))
        }
        return api
    }

    /// AiNew 家族预检开关：deep-fixes 构造器修复后 2026-12-19
    /// 五配置复测王二小 30/30、AiNew 站不崩，已默认放行；
    /// 带 -MMBlockHighRiskCsp 启动参数可恢复隔离（应急开关）。
    static func isHighRiskApi(_ api: String) -> Bool {
        let name = api.hasPrefix("csp_") ? String(api.dropFirst(4)) : api
        return name.hasPrefix("AiNew") || name.hasPrefix("AiPan")
            || name.hasPrefix("AiQw")
            || name.contains(".AiNew") || name.contains(".AiPan")
    }
    static var allowHighRiskCsp: Bool {
        !ProcessInfo.processInfo.arguments.contains("-MMBlockHighRiskCsp")
    }

    private func invoke(config: SourceConfig, method: String, args: [Any]) async throws -> String {
        if Self.isHighRiskApi(config.api), !Self.allowHighRiskCsp {
            throw EngineError.network(
                "该源为 AiNew 类高危形态，已预检隔离跳过（\(config.api)）")
        }
        if CspCrashGuard.isQuarantined(api: config.api) {
            throw EngineError.cspQuarantined(api: config.api, name: config.name)
        }
        let handle = try await spiderHandle(config: config)
        let argsData = try JSONSerialization.data(withJSONObject: args)
        let argsJSON = String(decoding: argsData, as: UTF8.self)
        do {
            // Codex aef0369 合并：JNI 串行队列+超时唤醒，避免 Zero 卡死拖住调用方。
            let result = try await CspWorker.run(timeout: 90, stage: "「\(config.name)」\(method)") { [runtime] in
                let marker = CspCrashGuard.begin(api: config.api, name: config.name, method: method)
                defer { CspCrashGuard.end(marker) }
                return try runtime.invokeSpider(handle: handle, method: method, argsJSON: argsJSON)
            }
            CspCrashGuard.recordSuccess(api: config.api)
            return result
        } catch let timeout as CspWorker.Timeout {
            // 超时实例回收：排队等当前 JNI 结束后销毁，下次调用重建。
            lock.withLock { handles[config.id] = nil }
            CspWorker.enqueue { [runtime] in runtime.destroySpider(handle: handle) }
            throw EngineError.network(timeout.localizedDescription)
        }
    }

    private func spiderHandle(config: SourceConfig) async throws -> String {
        let cached: String? = lock.withLock {
            guard var record = handles[config.id] else { return nil }
            record.lastUsed = Date()
            handles[config.id] = record
            return record.handle
        }
        if let cached { return cached }

        let (jarURL, manifest) = try await prepareJar(config: config)
        if manifest.needsNative {
            AppLogger.shared.log(
                "CSP", "jar 含 .so \(manifest.nativeLibraries)，走纯 Java 与内置 native shim 兼容路径")
        }
        // 守卫壳真类无 Guard 后缀（壳桩类从不加载）；缓存命中时
        // wasGuardUnwrapped 可能缺失（旧 meta/已解壳 spider.jar），
        // 故 Guard 后缀默认剥离，剥离后找不到再回退原名重试。
        var api = config.api
        if api.hasSuffix("Guard") {
            api = String(api.dropLast("Guard".count))
        }
        let className = Self.spiderClassName(api: api)
        let ext = config.ext
        // 统一经 CspWorker.run 异步派发到 64MB 大栈线程，严禁在 Swift 协作线程池同步阻塞 semaphore.wait。
        // 尝试顺序：剥 Guard 名 -> NoSuchMethodError 时同名自愈重试一次
        // （失败已释放 loader，新 loader 加载持久化构造器需求后重转
        // 缺失类即可恢复）-> 原 Guard 名。全失败时抛首次剥离的真实
        // 错误，不让回退原名的 ClassNotFound 掩盖真因。
        func attempt(_ targetClass: String) async throws -> String {
            let handle = try await CspWorker.run(timeout: 60, stage: "「\(config.name)」createSpider") { [runtime] in
                let marker = CspCrashGuard.begin(api: config.api, name: config.name, method: "createSpider")
                defer { CspCrashGuard.end(marker) }
                return try runtime.createSpider(convertedJar: jarURL, className: targetClass, ext: ext)
            }
            CspCrashGuard.recordSuccess(api: config.api)
            return handle
        }
        let handle: String
        do {
            handle = try await attempt(className)
        } catch let firstError {
            var recovered: String?
            if "\(firstError)".contains("NoSuchMethodError") {
                recovered = try? await attempt(className)
            }
            if recovered == nil, api != config.api {
                recovered = try? await attempt(Self.spiderClassName(api: config.api))
            }
            guard let recovered else { throw firstError }
            handle = recovered
        }
        var evicted: [String] = []
        lock.withLock {
            handles[config.id] = HandleRecord(handle: handle, lastUsed: Date())
            while handles.count > maxCachedHandles {
                guard let victim = handles
                    .filter({ $0.key != config.id })
                    .min(by: { $0.value.lastUsed < $1.value.lastUsed }) else { break }
                handles.removeValue(forKey: victim.key)
                evicted.append(victim.value.handle)
            }
        }
        for staleHandle in evicted {
            CspWorker.enqueue { [runtime] in runtime.destroySpider(handle: staleHandle) }
        }
        return handle
    }

    private func setState(_ state: CspConversionState, md5: String) {
        lock.lock()
        conversionStates[md5] = state
        lock.unlock()
        CspConversionCenter.shared.update(md5: md5, state: state)
    }

    /// 导入后后台预热：对订阅内唯一 jar 提前下载+转换（首次约 161 秒，
    /// Zero 解释），避免用户点开第一个 CSP 源时干等；进度经
    /// CspConversionCenter 供 UI 横幅展示。已转换的 jar 命中缓存秒过。
    static func prewarm(sources: [SourceConfig]) {
        var seen = Set<String>()
        let targets = sources.filter {
            $0.kind == .cspJar && ($0.jar.map { seen.insert($0).inserted } ?? false)
        }
        guard !targets.isEmpty else { return }
        Task.detached(priority: .utility) {
            let engine = EngineRegistry.shared.engine(for: .cspJar) as? CspEngine
            for target in targets {
                do {
                    _ = try await engine?.prepareJar(config: target)
                } catch {
                    AppLogger.shared.log(
                        "CSP", "预热失败 jar=\(target.jar ?? "-") 错误=\(error.localizedDescription)")
                }
            }
        }
    }
}

/// CSP jar 转换进度中心（UI 观察）：md5 → 状态。
/// 转换耗时量级分钟级，导入后后台跑、源管理页横幅提示，不阻塞使用。
final class CspConversionCenter: ObservableObject {
    static let shared = CspConversionCenter()
    @Published private(set) var states: [String: CspConversionState] = [:]

    private init() {}

    var isConverting: Bool {
        states.values.contains { $0 == .converting || $0 == .downloading }
    }

    func update(md5: String, state: CspConversionState) {
        DispatchQueue.main.async { self.states[md5] = state }
    }
}

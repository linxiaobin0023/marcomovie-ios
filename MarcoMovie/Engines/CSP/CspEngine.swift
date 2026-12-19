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

    private let runtime: JvmRuntime
    /// 源 id → Spider 实例句柄（runtime 侧注册表 id）。
    private var handles: [UUID: String] = [:]
    /// jar md5 → 转换状态（UI 徽标数据源，合并时接 Features 层）。
    private(set) var conversionStates: [String: CspConversionState] = [:]
    private let lock = NSLock()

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

    func category(config: SourceConfig, categoryId: String, page: Int) async throws -> [MediaItem] {
        // Spider.categoryContent(tid, pg, filter, extend)
        let json = try await invoke(
            config: config, method: "categoryContent",
            args: [categoryId, String(page), false, [String: String]()])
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

    func resolvePage(_ page: PlaySniffNeeded) async throws -> PlayResult {
        var result = try await WebViewEngine.sniff(url: page.url, headers: page.headers)
        if result.danmakuURL == nil { result.danmakuURL = page.danmakuURL }
        return result
    }

    // MARK: - jar 准备（下载 → 探查 → 转换，导入时与首次调用共用）

    /// 确保 jar 已下载并转换，返回 converted.jar 路径与清单。
    /// 转换在调用方队列执行（耗时十几秒量级，导入流程应后台调并报进度）。
    func prepareJar(config: SourceConfig) async throws -> (convertedJar: URL, manifest: CspJarManifest) {
        guard let jarURLString = config.jar, let jarURL = URL(string: jarURLString) else {
            throw EngineError.invalidConfig("CSP 源缺少 jar 地址（config.jar 为空）")
        }
        CspConversionCenter.shared.update(md5: jarURLString, state: .downloading)
        let data: Data
        do {
            let (downloaded, response) = try await URLSession.shared.data(from: jarURL)
            if let http = response as? HTTPURLResponse, http.statusCode != 200 {
                throw EngineError.network("jar 下载 HTTP \(http.statusCode)：\(jarURLString)")
            }
            data = downloaded
        } catch let error as EngineError {
            throw error
        } catch {
            throw EngineError.network("jar 下载失败：\(error.localizedDescription)")
        }

        let md5 = DexConversionPipeline.md5Hex(of: data)
        CspConversionCenter.shared.update(md5: jarURLString, state: .notStarted)
        var manifest = try DexConversionPipeline.probeManifest(jarData: data)
        var jarData = data
        // DexNative 守卫壳（王二小）：S-box 解密 assets/*.guard 得真 jar
        // 再走 dex2jar 管线；解密失败在此明确报错，不拿壳 dex 硬跑。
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

        // spider.jar 落盘解壳后的真 jar（非壳时即原始 jar）；
        // converterVersion 已 bump，旧壳转换产物自动失效重转。
        try jarData.write(to: jarFile, options: .atomic)
        if DexConversionPipeline.isConverted(md5: md5) {
            setState(.ready(needsNative: manifest.needsNative), md5: md5)
            return (convertedJar, manifest)
        }

        setState(.converting, md5: md5)
        let started = Date()
        do {
            try runtime.convertDex(
                jarFile: jarFile, dexEntries: manifest.dexEntries, outputJar: convertedJar)
        } catch {
            setState(.failed(String(describing: error)), md5: md5)
            throw error
        }
        let meta = CspJarMeta(
            md5: md5, sourceURL: jarURLString,
            dexEntries: manifest.dexEntries,
            nativeLibraries: manifest.nativeLibraries,
            hasAssets: manifest.hasAssets,
            converterVersion: DexConversionPipeline.converterVersion,
            convertedAt: Date(),
            conversionSeconds: Date().timeIntervalSince(started))
        if let encoded = try? JSONEncoder().encode(meta) {
            try? encoded.write(to: dir.appendingPathComponent("meta.json"), options: .atomic)
        }
        setState(.ready(needsNative: manifest.needsNative), md5: md5)
        AppLogger.shared.log(
            "CSP", "jar 转换完成 md5=\(md5) dex=\(manifest.dexEntries.count) "
                + "needsNative=\(manifest.needsNative)")
        return (convertedJar, manifest)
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
        if CspCrashGuard.isBlacklisted(api: config.api) {
            throw EngineError.network("该源上次导致 JVM 崩溃，已隔离跳过（\(config.api)）")
        }
        let handle = try await spiderHandle(config: config)
        let argsData = try JSONSerialization.data(withJSONObject: args)
        let argsJSON = String(decoding: argsData, as: UTF8.self)
        do {
            // Codex aef0369 合并：JNI 串行队列+超时唤醒，避免 Zero 卡死拖住调用方。
            return try await CspWorker.run(timeout: 90, stage: "「\(config.name)」\(method)") { [runtime] in
                CspCrashGuard.begin(api: config.api, name: config.name, method: method)
                defer { CspCrashGuard.end() }
                return try runtime.invokeSpider(handle: handle, method: method, argsJSON: argsJSON)
            }
        } catch let timeout as CspWorker.Timeout {
            // 超时实例回收：排队等当前 JNI 结束后销毁，下次调用重建。
            lock.lock(); handles[config.id] = nil; lock.unlock()
            CspWorker.enqueue { [runtime] in runtime.destroySpider(handle: handle) }
            throw EngineError.network(timeout.localizedDescription)
        }
    }

    private func spiderHandle(config: SourceConfig) async throws -> String {
        lock.lock()
        let cached = handles[config.id]
        lock.unlock()
        if let cached { return cached }

        let (convertedJar, manifest) = try await prepareJar(config: config)
        if manifest.needsNative {
            AppLogger.shared.log(
                "CSP", "jar 含 .so \(manifest.nativeLibraries)，走纯 Java 与内置 native shim 兼容路径")
        }
        // 守卫壳配置 api 带 *Guard 后缀（壳桩类名），真 jar 里类名无后缀
        // （王二小 97 站全量核对：剥 Guard 后全部命中）。
        var api = config.api
        if manifest.wasGuardUnwrapped, api.hasSuffix("Guard") {
            api = String(api.dropLast("Guard".count))
        }
        CspCrashGuard.begin(api: config.api, name: config.name, method: "createSpider")
        let handle: String
        do {
            handle = try runtime.createSpider(
                convertedJar: convertedJar,
                className: Self.spiderClassName(api: api),
                ext: config.ext)
        } catch {
            CspCrashGuard.end()
            throw error
        }
        CspCrashGuard.end()
        lock.lock()
        handles[config.id] = handle
        lock.unlock()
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

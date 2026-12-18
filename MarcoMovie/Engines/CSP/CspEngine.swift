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
    }

    // MARK: - SourceEngine

    func home(config: SourceConfig) async throws -> (categories: [MediaCategory], items: [MediaItem]) {
        let json = try await invoke(config: config, method: "homeContent", args: [true])
        return try CspResultParser.parseHome(json: json)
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
        return try CspResultParser.parsePlay(json: json, episode: episode)
    }

    // MARK: - jar 准备（下载 → 探查 → 转换，导入时与首次调用共用）

    /// 确保 jar 已下载并转换，返回 converted.jar 路径与清单。
    /// 转换在调用方队列执行（耗时十几秒量级，导入流程应后台调并报进度）。
    func prepareJar(config: SourceConfig) async throws -> (convertedJar: URL, manifest: CspJarManifest) {
        guard let jarURLString = config.jar, let jarURL = URL(string: jarURLString) else {
            throw EngineError.invalidConfig("CSP 源缺少 jar 地址（config.jar 为空）")
        }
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
        let manifest = try DexConversionPipeline.probeManifest(jarData: data)
        let dir = try DexConversionPipeline.jarDirectory(md5: md5)
        let jarFile = dir.appendingPathComponent("spider.jar")
        let convertedJar = dir.appendingPathComponent("converted.jar")

        if !FileManager.default.fileExists(atPath: jarFile.path) {
            try data.write(to: jarFile, options: .atomic)
        }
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
            converterVersion: "dex2jar-2.4+asm-frames-v1",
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

    private func invoke(config: SourceConfig, method: String, args: [Any]) async throws -> String {
        let handle = try await spiderHandle(config: config)
        let argsData = try JSONSerialization.data(withJSONObject: args)
        let argsJSON = String(decoding: argsData, as: UTF8.self)
        return try runtime.invokeSpider(handle: handle, method: method, argsJSON: argsJSON)
    }

    private func spiderHandle(config: SourceConfig) async throws -> String {
        lock.lock()
        let cached = handles[config.id]
        lock.unlock()
        if let cached { return cached }

        let (convertedJar, manifest) = try await prepareJar(config: config)
        if manifest.needsNative {
            AppLogger.shared.log(
                "CSP", "jar 含 .so \(manifest.nativeLibraries)，纯 Java 路径先行，"
                    + "命中 native 方法将明确报错（Phase 3b Unicorn）")
        }
        let handle = try runtime.createSpider(
            convertedJar: convertedJar,
            className: Self.spiderClassName(api: config.api),
            ext: config.ext)
        lock.lock()
        handles[config.id] = handle
        lock.unlock()
        return handle
    }

    private func setState(_ state: CspConversionState, md5: String) {
        lock.lock()
        conversionStates[md5] = state
        lock.unlock()
    }
}

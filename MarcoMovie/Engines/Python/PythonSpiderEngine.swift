#if MM_PYTHON_ENGINE
import Foundation
import CryptoKit

/// Python 源引擎（TVBox type=3、api 为 .py 的源）。
///
/// 调用约定（与安卓 Chaquopy 壳一致，bootstrap 负责签名回退）：
/// - `Spider().init(ext)`，ext 为 config.ext 原文（常为 JSON 字符串或 URL）
/// - home     → `homeContent(filter)`，返回 {class:[{type_id,type_name}], filters, list?}；
///              list 为空时 bootstrap 自动补调 `homeVideoContent()`
/// - category → `categoryContent(tid, pg, filter, extend)`，回退两参签名
/// - search   → `searchContent(key, quick, pg)`，回退 (key, quick) / (key, pg)
/// - detail   → `detailContent([vod_id])`，vod_play_from 以 $$$ 分线路、
///              vod_play_url 以 # 分集、集名与地址以 $ 分隔（CmsParser 已处理）
/// - play     → `playerContent(flag, id, vipFlags)`，返回 {parse, jx, url, header}
/// 返回 dict 或 JSON 字符串均可，bootstrap 统一成 JSON 后喂 CmsParser，
/// 与 JS 引擎共用同一套解析与 play 结果处理。
///
/// 类名暂用 PythonSpiderEngine，避免与 PlaceholderEngines.swift 里的占位
/// PythonEngine 重名；接线时删占位类并把 EngineRegistry 的 .python
/// 指向本类（或改名回 PythonEngine）。整文件由 MM_PYTHON_ENGINE 编译
/// 条件守卫：未链接 Python.xcframework 前不参与编译，不影响现有构建。
final class PythonSpiderEngine: SourceEngine {
    let kind: SourceKind = .python

    private struct ScriptMeta {
        let path: String
        let contentHash: String
        let mtime: Date?
        let cachedAt: Date
    }

    private let callTimeout: TimeInterval
    private let cacheDirectory: URL
    private let cacheTTL: TimeInterval = 6 * 3600
    private var scriptMetaCache: [String: ScriptMeta] = [:]
    private let metaLock = NSLock()

    init(callTimeout: TimeInterval = 30) {
        self.callTimeout = callTimeout
        let support = FileManager.default.urls(for: .applicationSupportDirectory,
                                               in: .userDomainMask).first!
        cacheDirectory = support
            .appendingPathComponent("MarcoMovie", isDirectory: true)
            .appendingPathComponent("pycache", isDirectory: true)
        try? FileManager.default.createDirectory(at: cacheDirectory,
                                                 withIntermediateDirectories: true)
    }

    // MARK: SourceEngine

    func home(config: SourceConfig) async throws -> (categories: [MediaCategory], items: [MediaItem]) {
        let json = try await call(config: config, method: "home", args: [true])
        SourceFilterDefinitionStore.shared.record(
            SourceFilterParser.parse(json: json), for: config)
        let result = try CmsParser.parseHome(data: Data(json.utf8))
        AppLogger.shared.log("PY", "home 源=\(config.name) 分类=\(result.categories.count) 条目=\(result.items.count)")
        if result.categories.isEmpty && result.items.isEmpty {
            throw EngineError.emptyResult("Python 源「\(config.name)」首页没有返回分类和条目")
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
        let json = try await call(config: config, method: "category",
                                  args: [categoryId, pg, !extend.isEmpty, extend])
        SourceFilterDefinitionStore.shared.record(
            SourceFilterParser.parse(json: json), for: config)
        return try CmsParser.parseList(data: Data(json.utf8))
    }

    func search(config: SourceConfig, keyword: String, page: Int) async throws -> [MediaItem] {
        let trimmed = keyword.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw EngineError.invalidConfig("搜索关键词为空")
        }
        let pg = max(page, 1)
        let quick = config.quickSearch ?? true
        let json = try await call(config: config, method: "search", args: [trimmed, quick, pg])
        return try CmsParser.parseList(data: Data(json.utf8))
    }

    func detail(config: SourceConfig, itemId: String) async throws -> MediaDetail {
        let json = try await call(config: config, method: "detail", args: [[itemId]])
        return try CmsParser.parseDetail(data: Data(json.utf8))
    }

    func play(config: SourceConfig, episode: PlayEpisode) async throws -> PlayResult {
        let flag = episode.flag ?? ""
        let json = try await call(config: config, method: "play",
                                  args: [flag, episode.urlHint, [String]()])
        do {
            return try JSEngine.parsePlayResult(json: json, config: config, episode: episode)
        } catch let sniff as PlaySniffNeeded {
            // parse=1 / jx=1：优先走订阅 parses 解析，再回落 WebView 嗅探（与 JS 引擎一致）。
            AppLogger.shared.log("PY", "play parse/jx=1 转解析嗅探 源=\(config.name) page=\(sniff.url.prefix(120))")
            return try await PlayParseResolver.resolve(page: sniff, config: config)
        }
    }

    // MARK: 脚本获取与调用

    private func call(config: SourceConfig, method: String, args: [Any]) async throws -> String {
        let meta = try await resolveScriptMeta(config: config)
        let ext = config.ext ?? ""
        let key = ext.isEmpty ? meta.contentHash : Self.md5Hex(meta.contentHash + "|" + ext)
        return try await PythonRuntime.shared.call(
            key: key, scriptPath: meta.path, ext: ext,
            method: method, args: args, timeout: callTimeout)
    }

    /// 内存缓存 (api -> path + contentHash)，热路径 O(1) 命中，不再每次调用读盘算 MD5。
    private func resolveScriptMeta(config: SourceConfig) async throws -> ScriptMeta {
        let api = config.api.trimmingCharacters(in: .whitespacesAndNewlines)
        let isRemote = api.hasPrefix("http://") || api.hasPrefix("https://")
        let cached = metaLock.withLock { scriptMetaCache[api] }

        if let cached {
            if isRemote {
                if Date().timeIntervalSince(cached.cachedAt) < cacheTTL {
                    return cached
                }
            } else {
                let mtime = (try? FileManager.default.attributesOfItem(atPath: cached.path)[.modificationDate] as? Date)
                if mtime == cached.mtime {
                    return cached
                }
            }
        }

        let scriptPath = try await localScriptPath(config: config)
        let content = FileManager.default.contents(atPath: scriptPath) ?? Data()
        let contentHash = Self.md5Hex(data: content)
        let mtime = (try? FileManager.default.attributesOfItem(atPath: scriptPath)[.modificationDate] as? Date)
        let meta = ScriptMeta(path: scriptPath, contentHash: contentHash, mtime: mtime, cachedAt: Date())
        metaLock.withLock { scriptMetaCache[api] = meta }
        return meta
    }

    /// api 为 http(s) .py 地址时下载到沙盒缓存（TTL 6h，刷新失败用旧缓存，
    /// 与 JSScriptCache 同策略）；api 为本地路径时直接用。
    private func localScriptPath(config: SourceConfig) async throws -> String {
        let api = config.api.trimmingCharacters(in: .whitespacesAndNewlines)
        guard api.hasPrefix("http://") || api.hasPrefix("https://") else {
            guard FileManager.default.fileExists(atPath: api) else {
                throw EngineError.invalidConfig("Python 脚本不存在（\(SensitiveDataRedactor.displayHost(for: api))）")
            }
            return api
        }
        guard let url = URL(string: api) else {
            throw EngineError.invalidConfig("Python 脚本地址不合法（\(SensitiveDataRedactor.displayHost(for: api))）")
        }
        let cacheFile = cacheDirectory
            .appendingPathComponent(Self.md5Hex(api) + ".py")
        let age = (try? FileManager.default.attributesOfItem(atPath: cacheFile.path)[.modificationDate] as? Date)
            .map { Date().timeIntervalSince($0) }
        if let age, age < cacheTTL {
            return cacheFile.path
        }
        do {
            var request = URLRequest(url: url)
            request.timeoutInterval = 20
            for (k, v) in config.headers { request.setValue(v, forHTTPHeaderField: k) }
            let result = try await HTTPClient.shared.send(request: request)
            guard (200...299).contains(result.status), !result.data.isEmpty else {
                throw EngineError.network("Python 脚本下载失败 HTTP \(result.status) 源=\(config.name)")
            }
            try result.data.write(to: cacheFile, options: .atomic)
            AppLogger.shared.log("PY", "脚本已缓存 源=\(config.name) \(result.data.count)B")
            return cacheFile.path
        } catch {
            if FileManager.default.fileExists(atPath: cacheFile.path) {
                AppLogger.shared.log("PY", "脚本刷新失败用旧缓存 源=\(config.name) err=\(error)")
                return cacheFile.path
            }
            throw error
        }
    }

    static func md5Hex(_ text: String) -> String {
        md5Hex(data: Data(text.utf8))
    }

    static func md5Hex(data: Data) -> String {
        Insecure.MD5.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }
}
#endif

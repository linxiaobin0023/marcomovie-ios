import Foundation
import CryptoKit

/// 标准 CMS JSON 接口 → 本机沙箱插件包转换器。
///
/// 边界：
/// - 只在本机探测与生成，生成包走现有插件静态预览/确认安装流程；
/// - 不内置站点、不分发包，接口地址只进入本机包文件，不进日志；
/// - 插件 JS 只调用宿主 `host.fetch`，网络 origin 精确声明，不用通配；
/// - 现有插件详情映射只有一条线路，多线路按「线路名 · 集名」平铺，
///   集号编码线路序号，播放时回查详情取最新直链。
/// - version / updateURL / shortDrama 参数供 AI 制作脚本同口径生成
///   分发包（scripts/make-source.py）与未来复用，App 内转换界面不
///   暴露这些入口（制作源不放 App 端，2026-12-27 用户纠正）。
struct MacCMSPluginConversion {
    let packageData: Data
    let preview: HGPluginPreview
    let warnings: [String]
    /// 探测确认的分类动作（"detail" / "list"），与现有 CMS 引擎容错口径一致。
    let categoryAction: String
}

enum MacCMSConvertError: Error, LocalizedError {
    case invalidAddress(String)
    case unsupported(String)
    case network(String)

    var errorDescription: String? {
        switch self {
        case .invalidAddress(let message):
            return "接口地址不合法：\(message)"
        case .unsupported(let message):
            return "不支持转换：\(message)"
        case .network(let message):
            return "探测失败：\(message)"
        }
    }
}

enum MacCMSPluginConverter {
    typealias Fetcher = (URL) async throws -> Data

    static let maxMediaOrigins = 32
    static let maxChannels = 200
    /// 平铺集号编码：lineIndex * stride + episodeIndex + 1。
    static let episodeStride = 100_000

    // MARK: - 入口

    static func convert(name: String,
                        api: String,
                        headers: [String: String] = [:],
                        timeoutSeconds: Double = 12,
                        fetcher: Fetcher? = nil,
                        version: String = "1.0.0",
                        updateURL: String? = nil,
                        shortDrama: Bool = false) async throws -> MacCMSPluginConversion {
        let version = try validatedVersion(version)
        let updateURL = try validatedUpdateURL(updateURL)
        let candidates = try candidateAPIs(api: api)
        let (safeHeaders, droppedHeaders) = sanitizedHeaders(headers)
        let fetch = fetcher ?? { url in
            try await HTTPClient.shared.getData(url: url, headers: safeHeaders)
        }

        var failures: [String] = []
        for candidate in candidates {
            do {
                let probe = try await probe(api: candidate,
                                            timeoutSeconds: timeoutSeconds,
                                            fetch: fetch,
                                            shortDrama: shortDrama)
                var warnings = probe.warnings
                var categories = probe.categories
                if shortDrama {
                    let filtered = filterShortDramaCategories(categories)
                    categories = filtered.categories
                    if filtered.matched {
                        warnings.append("短剧模板：已只保留命中短剧关键词的 \(categories.count) 个分类。")
                    } else {
                        warnings.append("短剧模板：分类里没有命中短剧关键词，已保留全部 \(categories.count) 个分类，请确认该接口确为短剧内容。")
                    }
                }
                if droppedHeaders {
                    warnings.append("原源的登录类请求头未写入插件包；若接口依赖登录状态，插件源可能无数据。")
                }
                if probe.detail.lines.count > 1 {
                    warnings.append("详情有多条线路；插件源会按「线路名 · 集名」平铺选集，原源的线路切换保持不变。")
                }
                warnings.append("分类在转换时写入插件包；站点分类变化后可重新转换。")
                let packageData = try generatePackage(
                    name: displayName(name: name, api: candidate, shortDrama: shortDrama),
                    api: candidate,
                    headers: safeHeaders,
                    categories: categories,
                    mediaOrigins: probe.mediaOrigins,
                    categoryAction: probe.categoryAction,
                    preferredLineNames: probe.preferredLineNames,
                    version: version,
                    updateURL: updateURL,
                    kind: shortDrama ? "short-drama" : "cms-json")
                let preview = try HGPluginPackage.preview(packageData)
                AppLogger.shared.log("CONVERT",
                    "接口转换探测通过 分类=\(probe.categories.count) 媒体域名=\(probe.mediaOrigins.count)")
                return MacCMSPluginConversion(packageData: packageData,
                                              preview: preview,
                                              warnings: warnings,
                                              categoryAction: probe.categoryAction)
            } catch let error as MacCMSConvertError {
                failures.append(error.errorDescription ?? "探测失败")
            } catch {
                failures.append(error.localizedDescription)
            }
        }
        // 多个候选都失败时只报第一条具体原因，避免把地址形态细节堆给用户。
        throw MacCMSConvertError.unsupported(
            failures.first ?? "未探测到标准接口结构")
    }

    // MARK: - 候选接口地址

    /// 已有 CMS 源通常是完整接口地址，直接用；用户只填站点根地址时，
    /// 依次补标准接口路径探测。已带路径的地址不擅自改写。
    static func candidateAPIs(api: String) throws -> [String] {
        let trimmed = api.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              var components = URLComponents(string: trimmed),
              let scheme = components.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              components.host != nil else {
            throw MacCMSConvertError.invalidAddress("请输入 http(s) 接口地址")
        }
        components.scheme = scheme
        let path = components.path
        if path.isEmpty || path == "/" {
            var result: [String] = []
            for suffix in ["api.php/provide/vod/", "api.php/provide/vod",
                           "api.php/provide/vod/at/json/"] {
                var candidate = components
                candidate.path = "/" + suffix
                if let url = candidate.url {
                    result.append(url.absoluteString)
                }
            }
            return result
        }
        guard let url = components.url else {
            throw MacCMSConvertError.invalidAddress("地址无法解析")
        }
        return [url.absoluteString]
    }

    static func pluginID(api: String, kind: String = "cms-json") -> String {
        // 默认 kind 保持旧种子（存量转换源 ID 不变）；短剧/自定义模板
        // 用 kind 参与种子，与普通转换源并存不互相覆盖。
        let seed = kind == "cms-json"
            ? api.trimmingCharacters(in: .whitespacesAndNewlines)
            : kind + "|" + api.trimmingCharacters(in: .whitespacesAndNewlines)
        let digest = SHA256.hash(data: Data(seed.utf8))
        let hex = digest.map { String(format: "%02x", $0) }.joined()
        return "local.converted.\(hex.prefix(16))"
    }

    static func displayName(name: String, api: String, shortDrama: Bool = false) -> String {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        var base = trimmed.isEmpty ? (URL(string: api)?.host ?? "转换源") : trimmed
        if base.hasSuffix("（插件源）") { base = String(base.dropLast(5)) }
        if shortDrama { base = ensureShortDramaName(base) }
        return "\(base)（插件源）"
    }

    // MARK: - 版本 / 更新地址 / 短剧模板助手（脚本同口径，无 UI 入口）

    /// 版本号校验：非空、长度与字符受限（进 manifest 与包文件名）。
    static func validatedVersion(_ raw: String) throws -> String {
        let version = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !version.isEmpty, version.count <= 32,
              version.range(of: #"^[A-Za-z0-9][A-Za-z0-9._+\-]*$"#,
                            options: .regularExpression) != nil else {
            throw MacCMSConvertError.invalidAddress(
                "版本号不合法：请用如 1.0.0 的形式（字母、数字、点、横线）")
        }
        return version
    }

    /// 更新地址校验：可空；给了必须 https 且无账号密码，
    /// 与现有插件自动更新口径一致（http 明示拒绝，不静默降级）。
    static func validatedUpdateURL(_ raw: String?) throws -> String? {
        let text = (raw ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        if text.isEmpty { return nil }
        guard let url = URL(string: text), let host = url.host, !host.isEmpty,
              url.user == nil, url.password == nil else {
            throw MacCMSConvertError.invalidAddress("更新地址不合法，请输入完整的 https 地址")
        }
        guard url.scheme?.lowercased() == "https" else {
            throw MacCMSConvertError.invalidAddress(
                "更新地址必须是 https（http 已拒绝，自动更新只接受 https）")
        }
        return text
    }

    /// 短剧分类关键词（与短剧数据层强/中关键词同口径）。
    static let shortDramaKeywords = ["微短剧", "短剧", "竖屏剧",
                                     "竖屏", "漫剧", "动态漫", "短视频剧"]

    static func isShortDramaCategory(_ name: String) -> Bool {
        shortDramaKeywords.contains { name.contains($0) }
    }

    /// 短剧模板分类过滤：有命中只留命中；无命中保留全部并由调用方警告。
    static func filterShortDramaCategories(_ categories: [MediaCategory])
        -> (categories: [MediaCategory], matched: Bool) {
        let kept = categories.filter { isShortDramaCategory($0.name) }
        if kept.isEmpty { return (categories, false) }
        return (kept, true)
    }

    /// 名称确保含「短剧」：已含不重复加。
    static func ensureShortDramaName(_ name: String) -> String {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.contains("短剧") { return trimmed }
        return trimmed.isEmpty ? "短剧" : "\(trimmed)短剧"
    }

    /// 只保留非登录类请求头进包；Cookie / Authorization / token 类一律不写。
    static func sanitizedHeaders(_ headers: [String: String])
        -> (headers: [String: String], droppedSensitive: Bool) {
        let allowed: Set<String> = ["user-agent", "referer", "accept",
                                    "accept-language", "origin"]
        var result: [String: String] = [:]
        var dropped = false
        for (key, value) in headers {
            let normalized = key.lowercased()
            if allowed.contains(normalized) {
                result[key] = value
            } else if !value.isEmpty {
                dropped = true
            }
        }
        return (result, dropped)
    }

    /// 精确 origin（scheme://host[:port]）。现有沙箱白名单不支持通配，
    /// 这里也绝不生成通配，避免把任意子域一起放开。
    static func origin(for urlString: String?) -> String? {
        guard let urlString,
              let url = URL(string: urlString),
              let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              let host = url.host else { return nil }
        return "\(scheme)://\(host.lowercased())" + (url.port.map { ":\($0)" } ?? "")
    }

    // MARK: - 探测

    private struct ProbeResult {
        let categories: [MediaCategory]
        let detail: MediaDetail
        let mediaOrigins: [String]
        let categoryAction: String
        let warnings: [String]
        /// 探测时实测首集清单可拉取的线路名（平铺排序优先，避免坏线路排第一）。
        let preferredLineNames: [String]
    }

    private static func probe(api: String,
                              timeoutSeconds: Double,
                              fetch: @escaping Fetcher,
                              shortDrama: Bool = false) async throws -> ProbeResult {
        // 1) 首页：分类 + 列表结构。
        let homeData = try await fetchQuery(api: api, query: [("ac", "list")],
                                            stage: "首页", timeoutSeconds: timeoutSeconds,
                                            fetch: fetch)
        let homeRoot = try jsonRoot(homeData, stage: "首页")
        guard hasArray(homeRoot, keys: ["class", "types"]) else {
            throw MacCMSConvertError.unsupported("首页响应缺分类结构")
        }
        guard hasArray(homeRoot, keys: ["list", "data"]) else {
            throw MacCMSConvertError.unsupported("首页响应缺列表结构")
        }
        let home = try parseOrUnsupported { try CmsParser.parseHome(data: homeData) }
        guard !home.categories.isEmpty else {
            throw MacCMSConvertError.unsupported("首页没有可用分类")
        }
        guard !home.items.isEmpty else {
            throw MacCMSConvertError.unsupported("首页没有可用条目")
        }
        try requireNumericIDs(home.items, stage: "首页")

        var warnings: [String] = []
        var mediaOrigins = Set<String>()
        collectPosterOrigins(home.items, into: &mediaOrigins)

        // 父分类（如「电影片/连续剧」）在常见站点按 t 查询返回空，
        // 条目只挂子分类：探测与货架都只用子分类，父分类不进包，
        // 否则前几个分类全空会误判接口不支持、货架上也是空架。
        // 2026-12-27 真实接口实按复现（前 3 分类均为父分类）。
        let (leafCategories, parentCount) = leafCategories(
            categories: home.categories, homeRoot: homeRoot)
        if parentCount > 0 {
            warnings.append("已跳过 \(parentCount) 个父分类（条目挂在其子分类下，子分类已保留）。")
        }

        // 2) 分类：先 ac=detail，空/解析失败再 ac=list（对齐现有 CMS 引擎）。
        var categoryAction: String?
        var categoryItems: [MediaItem] = []
        // 短剧模板优先探测短剧分类，详情样本尽量落在短剧内容上。
        let probeCategories = shortDrama
            ? leafCategories.sorted {
                isShortDramaCategory($0.name)
                    && !isShortDramaCategory($1.name)
              }
            : leafCategories
        for category in probeCategories.prefix(6) {
            for action in ["detail", "list"] {
                let data: Data
                do {
                    data = try await fetchQuery(
                        api: api,
                        query: [("ac", action), ("t", category.id), ("pg", "1")],
                        stage: "分类", timeoutSeconds: timeoutSeconds, fetch: fetch)
                } catch let error as MacCMSConvertError {
                    // 网络/超时直接明示，不再逐分类逐动作重试拖长探测。
                    if case .network = error { throw error }
                    continue
                }
                guard let items = try? CmsParser.parseList(data: data),
                      !items.isEmpty else { continue }
                categoryAction = action
                categoryItems = items
                break
            }
            if categoryAction != nil { break }
        }
        guard let categoryAction else {
            throw MacCMSConvertError.unsupported("分类接口没有返回条目，无法确认列表结构")
        }
        try requireNumericIDs(categoryItems, stage: "分类")
        collectPosterOrigins(categoryItems, into: &mediaOrigins)

        // 3) 搜索：结构必须可解析；结果为空只警告（可能是站点搜索关闭/关键词不命中）。
        let sampleTitle = (categoryItems.first ?? home.items.first)?.title ?? ""
        var searchConfirmed = false
        var searchHasResults = false
        for keyword in searchKeywords(sampleTitle) {
            let data: Data
            do {
                data = try await fetchQuery(
                    api: api,
                    query: [("ac", "detail"), ("wd", keyword), ("pg", "1")],
                    stage: "搜索", timeoutSeconds: timeoutSeconds, fetch: fetch)
            } catch let error as MacCMSConvertError {
                if case .network = error { throw error }
                continue
            }
            guard let root = try? jsonRoot(data, stage: "搜索"),
                  hasArray(root, keys: ["list", "data"]) else { continue }
            searchConfirmed = true
            let items = (try? CmsParser.parseList(data: data)) ?? []
            if !items.isEmpty {
                searchHasResults = true
                collectPosterOrigins(items, into: &mediaOrigins)
                break
            }
        }
        guard searchConfirmed else {
            throw MacCMSConvertError.unsupported("搜索接口结构不符合标准形态")
        }
        if !searchHasResults {
            warnings.append("搜索接口结构已确认，但探测关键词无结果；转换后请实际搜一次确认。")
        }

        // 4) 详情：必须有可播放 http(s) 直链分集。
        let sample = categoryItems.first ?? home.items[0]
        let detailData = try await fetchQuery(
            api: api, query: [("ac", "detail"), ("ids", sample.id)],
            stage: "详情", timeoutSeconds: timeoutSeconds, fetch: fetch)
        let detail = try parseOrUnsupported { try CmsParser.parseDetail(data: detailData) }
        let playable = detail.lines.flatMap { $0.episodes }.filter {
            isHTTPURL(playableURL($0.urlHint))
        }
        guard !playable.isEmpty else {
            throw MacCMSConvertError.unsupported(
                "详情分集不是 http(s) 直链（可能需要网页解析），插件源无法直接播放")
        }
        let nonPlayableCount = detail.lines.flatMap { $0.episodes }.count - playable.count
        if nonPlayableCount > 0 {
            warnings.append("详情样本中有 \(nonPlayableCount) 集不是直链，插件源选集会跳过这类分集。")
        }
        collectPosterOrigins([detail.item], into: &mediaOrigins)
        for episode in playable {
            if let origin = origin(for: playableURL(episode.urlHint)) {
                mediaOrigins.insert(origin)
            }
        }
        if let apiOrigin = origin(for: api) {
            mediaOrigins.remove(apiOrigin)
        }
        var sortedOrigins = mediaOrigins.sorted()
        if sortedOrigins.count > maxMediaOrigins {
            sortedOrigins = Array(sortedOrigins.prefix(maxMediaOrigins))
            warnings.append("探测到的媒体域名较多，插件包只声明前 \(maxMediaOrigins) 个精确域名。")
        }
        var categories = leafCategories
        if categories.count > maxChannels {
            categories = Array(categories.prefix(maxChannels))
            warnings.append("分类较多，插件包只写入前 \(maxChannels) 个分类。")
        }
        // 线路实测：首集 m3u8 清单能拉到 #EXTM3U 的线路优先平铺，
        // 详情自动播放首集不落在坏格式线路上。失败只降序不拒绝转换。
        var preferredLineNames: [String] = []
        for line in detail.lines {
            guard let episode = line.episodes.first(where: {
                playableURL($0.urlHint).lowercased().contains(".m3u8")
            }), let url = URL(string: playableURL(episode.urlHint)) else { continue }
            if let data = try? await AsyncTimeout.run(
                seconds: min(timeoutSeconds, 6), operation: { try await fetch(url) }),
               String(decoding: data.prefix(64), as: UTF8.self).contains("#EXTM3U") {
                preferredLineNames.append(line.name)
            }
        }
        return ProbeResult(categories: categories,
                           detail: detail,
                           mediaOrigins: sortedOrigins,
                           categoryAction: categoryAction,
                           warnings: warnings,
                           preferredLineNames: preferredLineNames)
    }

    /// 子分类过滤：class/types 里 type_pid 指向的即父分类。
    /// 无父子结构（全 pid=0 或缺字段）时原样保留；过滤后为空也原样保留。
    static func leafCategories(categories: [MediaCategory],
                               homeRoot: [String: Any])
        -> (categories: [MediaCategory], parentCount: Int) {
        let raw = (homeRoot["class"] as? [Any])
            ?? (homeRoot["types"] as? [Any]) ?? []
        var parentIds = Set<String>()
        for element in raw {
            guard let dict = element as? [String: Any] else { continue }
            let pid: String?
            if let number = dict["type_pid"] as? NSNumber {
                pid = number.stringValue
            } else if let string = dict["type_pid"] as? String {
                pid = string.trimmingCharacters(in: .whitespaces)
            } else {
                pid = nil
            }
            if let pid, !pid.isEmpty, pid != "0" {
                parentIds.insert(pid)
            }
        }
        guard !parentIds.isEmpty else { return (categories, 0) }
        let leaf = categories.filter { !parentIds.contains($0.id) }
        guard !leaf.isEmpty else { return (categories, 0) }
        return (leaf, categories.count - leaf.count)
    }

    private static func fetchQuery(api: String,
                                   query: [(String, String)],
                                   stage: String,
                                   timeoutSeconds: Double,
                                   fetch: @escaping Fetcher) async throws -> Data {
        let url: URL
        do {
            url = try HttpCmsEngine.buildURL(api: api, query: query)
        } catch {
            throw MacCMSConvertError.invalidAddress("接口地址无法拼接查询参数")
        }
        do {
            return try await AsyncTimeout.run(seconds: timeoutSeconds) {
                try await fetch(url)
            }
        } catch let error as AsyncTimeout.TimeoutError {
            throw MacCMSConvertError.network("\(stage)请求超时（\(Int(error.seconds)) 秒），请稍后重试")
        } catch let error as MacCMSConvertError {
            throw error
        } catch {
            // 不把完整地址/响应体带进错误文案，避免查询参数外泄到截图与日志。
            throw MacCMSConvertError.network("\(stage)请求失败，请检查接口可用性后重试")
        }
    }

    private static func jsonRoot(_ data: Data, stage: String) throws -> [String: Any] {
        guard !data.isEmpty,
              let object = try? JSONSerialization.jsonObject(with: data) else {
            throw MacCMSConvertError.unsupported("\(stage)响应不是标准 JSON 结构")
        }
        if let dict = object as? [String: Any] { return dict }
        if let array = object as? [Any] { return ["list": array] }
        throw MacCMSConvertError.unsupported("\(stage)响应结构不符合标准形态")
    }

    private static func hasArray(_ root: [String: Any], keys: [String]) -> Bool {
        keys.contains { root[$0] is [Any] }
    }

    private static func parseOrUnsupported<T>(_ work: () throws -> T) throws -> T {
        do {
            return try work()
        } catch let error as EngineError {
            throw MacCMSConvertError.unsupported(error.errorDescription ?? "结构解析失败")
        }
    }

    /// 现有插件详情/播放映射只接受数字条目 id；非数字 id 硬转会详情全灭，明确拒绝。
    private static func requireNumericIDs(_ items: [MediaItem], stage: String) throws {
        let numeric = items.filter { Int($0.id) != nil && (Int($0.id) ?? 0) > 0 }
        guard !numeric.isEmpty else {
            throw MacCMSConvertError.unsupported(
                "\(stage)条目 id 不是数字，现有插件源详情无法映射")
        }
    }

    private static func searchKeywords(_ title: String) -> [String] {
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return ["剧"] }
        var keywords = [trimmed]
        let prefix = String(trimmed.prefix(2))
        if prefix != trimmed { keywords.append(prefix) }
        return keywords
    }

    private static func collectPosterOrigins(_ items: [MediaItem],
                                             into origins: inout Set<String>) {
        for item in items {
            if let origin = origin(for: item.posterURL) {
                origins.insert(origin)
            }
        }
    }

    /// 对齐现有 CMS play()：分集线索残留「标题$地址」时取 $ 后直链。
    static func playableURL(_ hint: String) -> String {
        let trimmed = hint.trimmingCharacters(in: .whitespacesAndNewlines)
        if let dollar = trimmed.lastIndex(of: "$") {
            let tail = String(trimmed[trimmed.index(after: dollar)...])
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if isHTTPURL(tail) { return tail }
        }
        return trimmed
    }

    private static func isHTTPURL(_ text: String) -> Bool {
        text.hasPrefix("http://") || text.hasPrefix("https://")
    }

    // MARK: - 多线路平铺（与生成 JS 同口径）

    struct FlattenedEpisode: Equatable {
        let epNum: Int
        let title: String
        let urlHint: String
        let lineName: String
    }

    static func flattenEpisodes(lines: [PlayLine]) -> [FlattenedEpisode] {
        // 与生成代码 parseLines 同序：m3u8 线路优先（平铺首集为自动播放目标）。
        func score(_ line: PlayLine) -> Int {
            let url = playableURL(line.episodes.first?.urlHint ?? "").lowercased()
            if url.contains(".m3u8") { return 0 }
            if url.contains(".mp4") { return 1 }
            return 2
        }
        let ordered = lines.enumerated().sorted {
            score($0.element) != score($1.element)
                ? score($0.element) < score($1.element)
                : $0.offset < $1.offset
        }.map(\.element)
        var result: [FlattenedEpisode] = []
        for (lineIndex, line) in ordered.enumerated() {
            for (episodeIndex, episode) in line.episodes.enumerated() {
                let url = playableURL(episode.urlHint)
                guard isHTTPURL(url) else { continue }
                let title = ordered.count > 1
                    ? "\(line.name) · \(episode.title)" : episode.title
                result.append(FlattenedEpisode(
                    epNum: lineIndex * episodeStride + episodeIndex + 1,
                    title: title,
                    urlHint: url,
                    lineName: line.name))
            }
        }
        return result
    }

    // MARK: - 生成插件包

    static func generatePackage(name: String,
                                api: String,
                                headers: [String: String],
                                categories: [MediaCategory],
                                mediaOrigins: [String],
                                categoryAction: String,
                                preferredLineNames: [String] = [],
                                version: String = "1.0.0",
                                updateURL: String? = nil,
                                kind: String = "cms-json") throws -> Data {
        guard let apiOrigin = origin(for: api) else {
            throw MacCMSConvertError.invalidAddress("接口地址无法解析域名")
        }
        var network: [String: Any] = [
            "origins": [apiOrigin],
            "mediaOrigins": mediaOrigins,
        ]
        var manifest: [String: Any] = [
            "id": pluginID(api: api, kind: kind),
            "name": name,
            "version": version,
            "author": "本机转换",
            "description": "由本机接口转换生成，仅保存在本机；原源保留不变，可切换对比。",
            "network": network,
            "capabilities": [
                "home": true,
                "category": true,
                "search": true,
                "detail": true,
                "playback": true,
            ],
            "catalog": [
                "channels": categories.map { ["id": $0.id, "label": $0.name] },
            ],
            "converted": [
                "kind": kind,
                "categoryAction": categoryAction,
            ],
        ]
        // 更新地址（https，已在入口校验）：写入 update.url 并把其
        // origin 精确声明进 releaseOrigins，自动更新只认该域名。
        if let updateURL, let releaseOrigin = origin(for: updateURL) {
            network["releaseOrigins"] = [releaseOrigin]
            manifest["network"] = network
            manifest["update"] = ["url": updateURL]
        }
        let package: [String: Any] = [
            "schemaVersion": 1,
            "manifest": manifest,
            "code": pluginCode(api: api, headers: headers,
                               categoryAction: categoryAction,
                               preferredLineNames: preferredLineNames),
        ]
        return try JSONSerialization.data(withJSONObject: package,
                                          options: [.sortedKeys])
    }

    private static func jsonLiteral(_ value: Any) -> String {
        guard let data = try? JSONSerialization.data(withJSONObject: [value]),
              let text = String(data: data, encoding: .utf8) else { return "null" }
        return String(text.dropFirst().dropLast())
    }

    static func pluginCode(api: String,
                           headers: [String: String],
                           categoryAction: String,
                           preferredLineNames: [String] = []) -> String {
        let template = #"""
        'use strict';
        var API = __API_JSON__;
        var HEADERS = __HEADERS_JSON__;
        var CATEGORY_ACTION = __CATEGORY_ACTION_JSON__;
        var LINE_ORDER = __LINE_ORDER_JSON__;
        var EPISODE_STRIDE = 100000;

        function str(v) {
          if (v === null || v === undefined || typeof v === 'boolean') return '';
          return String(v).trim();
        }
        function cleanText(v) {
          var text = str(v);
          if (!text) return '';
          text = text.replace(/<[^>]+>/g, ' ')
            .replace(/&nbsp;/g, ' ').replace(/&amp;/g, '&')
            .replace(/&lt;/g, '<').replace(/&gt;/g, '>')
            .replace(/&quot;/g, '"').replace(/&#39;/g, "'");
          return text.split(/\s+/).filter(function (p) { return p; }).join(' ');
        }
        function buildUrl(params) {
          var parts = API.split('?');
          var base = parts[0];
          var query = {};
          if (parts.length > 1) {
            parts.slice(1).join('?').split('&').forEach(function (pair) {
              if (!pair) return;
              var idx = pair.indexOf('=');
              var key = idx >= 0 ? pair.slice(0, idx) : pair;
              var value = idx >= 0 ? pair.slice(idx + 1) : '';
              try { query[decodeURIComponent(key)] = decodeURIComponent(value); }
              catch (e) { query[key] = value; }
            });
          }
          Object.keys(params).forEach(function (key) { query[key] = String(params[key]); });
          var encoded = Object.keys(query).map(function (key) {
            return encodeURIComponent(key) + '=' + encodeURIComponent(query[key]);
          }).join('&');
          return encoded ? base + '?' + encoded : base;
        }
        function fetchJson(params) {
          var response = host.fetch({
            url: buildUrl(params), method: 'GET',
            headers: HEADERS, timeoutMs: 10000
          });
          if (!response || response.status === 0) {
            throw new Error((response && response.error) || '接口请求失败');
          }
          if (!response.ok) throw new Error('接口 HTTP ' + response.status);
          var root = JSON.parse(response.text || '{}');
          if (Array.isArray(root)) return { list: root };
          return root || {};
        }
        function listOf(root) {
          if (Array.isArray(root.list)) return root.list;
          if (Array.isArray(root.data)) return root.data;
          return [];
        }
        function poster(v) {
          var text = str(v);
          if (text.indexOf('//') === 0) text = 'https:' + text;
          return /^https?:\/\//.test(text) ? text : '';
        }
        function mapItem(dict) {
          if (!dict || typeof dict !== 'object') return null;
          var id = parseInt(str(dict.vod_id), 10);
          var title = str(dict.vod_name);
          if (!(id > 0) || !title) return null;
          var remarks = str(dict.vod_remarks);
          // tags 只留真类型：备注/年份/地区拼进 tags 会污染
          // 首页筛选类型行（更新至第X集/2026/大陆…）。
          var tags = [str(dict.type_name), str(dict.vod_class)]
            .filter(function (p) { return p; });
          var total = 0;
          var matched = remarks.match(/(\d+)\s*集/);
          if (matched) total = parseInt(matched[1], 10) || 0;
          return {
            id: id,
            title: title,
            cover: poster(dict.vod_pic),
            year: str(dict.vod_year),
            area: str(dict.vod_area),
            tags: tags,
            description: cleanText(dict.vod_content || dict.vod_blurb),
            score: parseFloat(str(dict.vod_score)) || 0,
            total_episodes: total,
            is_finished: remarks.indexOf('完结') >= 0
          };
        }
        function mapItems(root) {
          return listOf(root).map(mapItem).filter(function (item) { return item; });
        }
        function pagination(root, page) {
          return {
            page: parseInt(str(root.page), 10) || page || 1,
            pages: parseInt(str(root.pagecount), 10) || 0,
            size: parseInt(str(root.limit), 10) || 24,
            total: parseInt(str(root.total), 10) || 0
          };
        }
        function playableUrl(hint) {
          var text = str(hint);
          var idx = text.lastIndexOf('$');
          if (idx >= 0) {
            var tail = text.slice(idx + 1).trim();
            if (/^https?:\/\//.test(tail)) return tail;
          }
          return text;
        }
        function parseLines(dict) {
          var fromRaw = str(dict.vod_play_from);
          var urlRaw = str(dict.vod_play_url);
          if (!urlRaw) return [];
          var names = fromRaw ? fromRaw.split('$$$') : [];
          var groups = urlRaw.split('$$$');
          var lines = [];
          groups.forEach(function (group, lineIndex) {
            var name = str(names[lineIndex]) || ('线路' + (lineIndex + 1));
            var episodes = [];
            group.split('#').forEach(function (part) {
              var segment = part.trim();
              if (!segment) return;
              var title = '';
              var hint = segment;
              var dollar = segment.indexOf('$');
              if (dollar >= 0) {
                title = segment.slice(0, dollar).trim();
                hint = segment.slice(dollar + 1).trim();
              }
              if (!title) title = '第' + (episodes.length + 1) + '集';
              var url = playableUrl(hint);
              if (!/^https?:\/\//.test(url)) return;
              episodes.push({ title: title, url: url });
            });
            if (episodes.length) lines.push({ name: name, episodes: episodes });
          });
          // 平铺后首集即详情自动播放目标：m3u8 线路优先，避免坏格式线路排第一。
          function lineScore(line) {
            var url = line.episodes[0] ? line.episodes[0].url.toLowerCase() : '';
            if (url.indexOf('.m3u8') >= 0) return 0;
            if (url.indexOf('.mp4') >= 0) return 1;
            return 2;
          }
          return lines.map(function (line, index) {
            var preferred = LINE_ORDER.indexOf(line.name);
            return { line: line, index: index,
                     score: (preferred >= 0 ? preferred : 100 + lineScore(line)) };
          }).sort(function (a, b) {
            return a.score - b.score || a.index - b.index;
          }).map(function (entry) { return entry.line; });
        }
        function flattenLines(lines) {
          var result = [];
          lines.forEach(function (line, lineIndex) {
            line.episodes.forEach(function (episode, episodeIndex) {
              result.push({
                ep_num: lineIndex * EPISODE_STRIDE + episodeIndex + 1,
                title: lines.length > 1 ? line.name + ' · ' + episode.title : episode.title,
                url: episode.url
              });
            });
          });
          return result;
        }
        function detailDict(id) {
          var root = fetchJson({ ac: 'detail', ids: id });
          var list = listOf(root);
          if (list.length && list[0] && typeof list[0] === 'object') return list[0];
          if (root.vod_id !== undefined) return root;
          throw new Error('详情接口没有返回条目');
        }
        function categoryPage(cate, page) {
          var first = fetchJson({ ac: CATEGORY_ACTION, t: cate, pg: page });
          var items = mapItems(first);
          if (items.length || page > 1) {
            return { items: items, pagination: pagination(first, page) };
          }
          var other = CATEGORY_ACTION === 'detail' ? 'list' : 'detail';
          var second = fetchJson({ ac: other, t: cate, pg: page });
          return { items: mapItems(second), pagination: pagination(second, page) };
        }

        module.exports = {
          home: function (input) {
            var first = fetchJson({ ac: CATEGORY_ACTION });
            var items = mapItems(first);
            if (items.length) {
              return { items: items, pagination: pagination(first, 1) };
            }
            var other = CATEGORY_ACTION === 'detail' ? 'list' : 'detail';
            var second = fetchJson({ ac: other });
            return { items: mapItems(second), pagination: pagination(second, 1) };
          },
          category: function (input) {
            return categoryPage(input.cate, Math.max(parseInt(input.page, 10) || 1, 1));
          },
          search: function (input) {
            var keyword = str(input.q);
            if (!keyword) throw new Error('搜索关键词为空');
            var page = Math.max(parseInt(input.page, 10) || 1, 1);
            var root = fetchJson({ ac: 'detail', wd: keyword, pg: page });
            return { items: mapItems(root), pagination: pagination(root, page) };
          },
          detail: function (input) {
            var dict = detailDict(input.id);
            var item = mapItem(dict);
            if (!item) throw new Error('详情接口没有返回条目');
            var lines = parseLines(dict);
            var flat = flattenLines(lines);
            var maxEpisodes = 0;
            lines.forEach(function (line) {
              maxEpisodes = Math.max(maxEpisodes, line.episodes.length);
            });
            item.episodes = flat.map(function (episode) {
              return { ep_num: episode.ep_num, title: episode.title };
            });
            item.total_episodes = Math.max(item.total_episodes || 0, maxEpisodes);
            return item;
          },
          playback: function (input) {
            var dict = detailDict(input.id);
            var flat = flattenLines(parseLines(dict));
            var ep = parseInt(input.ep, 10);
            for (var i = 0; i < flat.length; i++) {
              if (flat[i].ep_num === ep) {
                return { video_url: flat[i].url, headers: HEADERS };
              }
            }
            throw new Error('该集播放地址已变化，请重新进入详情');
          }
        };
        """#
        return template
            .replacingOccurrences(of: "__API_JSON__", with: jsonLiteral(api))
            .replacingOccurrences(of: "__HEADERS_JSON__", with: jsonLiteral(headers))
            .replacingOccurrences(of: "__CATEGORY_ACTION_JSON__",
                                  with: jsonLiteral(categoryAction))
            .replacingOccurrences(of: "__LINE_ORDER_JSON__",
                                  with: jsonLiteral(preferredLineNames))
    }
}
